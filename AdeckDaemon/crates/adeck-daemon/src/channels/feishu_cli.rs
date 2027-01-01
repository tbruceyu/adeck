use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::Result;
use serde::{Deserialize, Serialize};
use adeck_daemon_core::{Channel, ChannelKind, SessionKey};
use adeck_daemon_runtime::CoordinatorTurnStreamEvent;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio::sync::{watch, Notify, RwLock};
use tracing::{info, warn};
use uuid::Uuid;

use crate::channels::{BotCommand, ChannelRuntime, InboundEnvelope};

const CARDKIT_STEPS_PANEL_ID: &str = "steps_panel";
const CARDKIT_STEPS_ELEMENT_ID: &str = "md_steps";
const CARDKIT_STREAM_ELEMENT_ID: &str = "md_stream";
const CARDKIT_STREAM_FLUSH_INTERVAL: Duration = Duration::from_millis(280);
const CARDKIT_MARKDOWN_MAX_BYTES: usize = 28_000;
const CARDKIT_FINAL_MARKDOWN_WITH_STEPS_MAX_BYTES: usize = 18_000;
const CARDKIT_STEPS_MAX_BYTES: usize = 10_000;
const CARDKIT_MAX_RECORDED_STEPS: usize = 40;
const CARDKIT_INITIAL_CONTENT: &str = "Thinking…";
const CARDKIT_INITIAL_STEPS_CONTENT: &str = "*等待执行…*";
const CARDKIT_GENERATING_SUMMARY: &str = "Generating…";
const CARDKIT_SUMMARY_MAX_CHARS: usize = 96;

/// Fresh Feishu CLI (`lark-cli`) channel configuration (no legacy migration).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FeishuCliConfig {
    #[serde(default = "default_cli_path")]
    pub cli_path: String,
    #[serde(default = "default_profile")]
    pub profile: String,
    #[serde(default = "default_brand")]
    pub brand: String,
    #[serde(default)]
    pub app_id: Option<String>,
    #[serde(default)]
    pub bot_name: Option<String>,
    #[serde(default = "default_true")]
    pub group_enabled: bool,
    #[serde(default = "default_true")]
    pub group_mention_only: bool,
    #[serde(default)]
    pub bot_open_id: Option<String>,
    #[serde(default)]
    pub default_chat_id: Option<String>,
}

fn default_cli_path() -> String {
    "lark-cli".to_string()
}

fn default_profile() -> String {
    "default".to_string()
}

fn default_brand() -> String {
    "feishu".to_string()
}

fn default_true() -> bool {
    true
}

impl Default for FeishuCliConfig {
    fn default() -> Self {
        Self {
            cli_path: default_cli_path(),
            profile: default_profile(),
            brand: default_brand(),
            app_id: None,
            bot_name: None,
            group_enabled: true,
            group_mention_only: true,
            bot_open_id: None,
            default_chat_id: None,
        }
    }
}

fn configure_lark_cmd(cmd: &mut Command, cli_path: &str) {
    cmd.env("LARKSUITE_CLI_NO_UPDATE_NOTIFIER", "1");
    cmd.env("LARKSUITE_CLI_NO_SKILLS_NOTIFIER", "1");
    let mut entries: Vec<String> = Vec::new();
    if let Some(parent) = std::path::Path::new(cli_path)
        .parent()
        .and_then(|p| p.to_str())
        .filter(|s| !s.is_empty())
    {
        entries.push(parent.to_string());
    }
    if let Ok(existing) = std::env::var("PATH") {
        for part in existing.split(':').filter(|s| !s.is_empty()) {
            if !entries.iter().any(|e| e == part) {
                entries.push(part.to_string());
            }
        }
    }
    for fallback in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] {
        if !entries.iter().any(|e| e == fallback) {
            entries.push(fallback.to_string());
        }
    }
    cmd.env("PATH", entries.join(":"));
}

fn build_consume_command(cfg: &FeishuCliConfig) -> Command {
    let mut cmd = Command::new(&cfg.cli_path);
    configure_lark_cmd(&mut cmd, &cfg.cli_path);
    cmd.args([
        "event",
        "consume",
        "im.message.receive_v1",
        "--profile",
        &cfg.profile,
    ]);
    // Keep stdin open via a pipe: unbounded `lark-cli event consume` treats
    // stdin EOF (including `Stdio::null()`) as an immediate graceful exit signal.
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    cmd
}

fn is_ready_stderr_line(line: &str) -> bool {
    let trimmed = line.trim();
    if trimmed.is_empty() || trimmed.starts_with('{') {
        return false;
    }
    trimmed
        .to_ascii_lowercase()
        .starts_with("[event] ready")
}

async fn shutdown_consumer(
    child: &mut tokio::process::Child,
    child_stdin: Option<tokio::process::ChildStdin>,
) {
    // Closing stdin requests a graceful shutdown so lark-cli can clean up subscriptions.
    drop(child_stdin);
    if tokio::time::timeout(Duration::from_secs(3), child.wait())
        .await
        .is_err()
    {
        let _ = child.kill().await;
        let _ = child.wait().await;
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct BotIdentity {
    open_id: Option<String>,
    app_name: Option<String>,
}

fn parse_bot_identity_from_stdout(stdout: &str) -> Option<BotIdentity> {
    fn extract_from_value(v: &serde_json::Value) -> Option<BotIdentity> {
        let bot = v
            .get("data")
            .and_then(|d| d.get("bot"))
            .or_else(|| v.get("bot"))
            .or_else(|| v.get("data"))
            .unwrap_or(v);
        let open_id = bot
            .get("open_id")
            .and_then(|s| s.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string);
        let app_name = bot
            .get("app_name")
            .and_then(|s| s.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string);
        if open_id.is_some() || app_name.is_some() {
            Some(BotIdentity { open_id, app_name })
        } else {
            None
        }
    }

    let trimmed = stdout.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Ok(v) = serde_json::from_str::<serde_json::Value>(trimmed) {
        if let Some(identity) = extract_from_value(&v) {
            return Some(identity);
        }
    }
    if let Some(start) = trimmed.find('{') {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&trimmed[start..]) {
            if let Some(identity) = extract_from_value(&v) {
                return Some(identity);
            }
        }
    }
    for line in trimmed.lines().rev() {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(line.trim()) {
            if let Some(identity) = extract_from_value(&v) {
                return Some(identity);
            }
        }
    }
    None
}

async fn resolve_bot_identity(cfg: &FeishuCliConfig) -> Option<BotIdentity> {
    let mut cmd = Command::new(&cfg.cli_path);
    configure_lark_cmd(&mut cmd, &cfg.cli_path);
    cmd.args([
        "api",
        "GET",
        "/open-apis/bot/v3/info",
        "--as",
        "bot",
        "--profile",
        &cfg.profile,
    ]);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);

    let Ok(Ok(out)) = tokio::time::timeout(Duration::from_secs(10), cmd.output()).await else {
        return None;
    };
    if !out.status.success() {
        return None;
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    parse_bot_identity_from_stdout(&stdout)
}

fn mention_open_id(mention: &serde_json::Value) -> Option<&str> {
    mention
        .get("id")
        .and_then(|id| id.get("open_id").or(Some(id)))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn is_broadcast_mention(mention: &serde_json::Value) -> bool {
    if mention
        .get("key")
        .and_then(|v| v.as_str())
        .map(|k| k.trim().eq_ignore_ascii_case("@_all"))
        .unwrap_or(false)
    {
        return true;
    }
    mention_open_id(mention)
        .map(|id| id.eq_ignore_ascii_case("all"))
        .unwrap_or(false)
}

/// Returns true only when this specific bot is explicitly @-mentioned.
/// Never falls back to matching arbitrary user mentions or @all broadcasts.
fn is_bot_mentioned(
    mentions: Option<&Vec<serde_json::Value>>,
    bot_open_id: Option<&str>,
    bot_name: Option<&str>,
) -> bool {
    let Some(list) = mentions else {
        return false;
    };
    if list.is_empty() {
        return false;
    }

    let trimmed_open_id = bot_open_id.map(str::trim).filter(|s| !s.is_empty());
    if let Some(bot_id) = trimmed_open_id {
        return list
            .iter()
            .any(|m| !is_broadcast_mention(m) && mention_open_id(m) == Some(bot_id));
    }

    let trimmed_name = bot_name.map(str::trim).filter(|s| !s.is_empty());
    if let Some(expected_name) = trimmed_name {
        return list.iter().any(|m| {
            !is_broadcast_mention(m)
                && m.get("name")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    == Some(expected_name)
        });
    }

    false
}

/// Supervise `lark-cli event consume im.message.receive_v1` as an NDJSON stream,
/// mapping each Feishu topic/thread to an automatically isolated AdeckDaemon session.
pub async fn run_loop(
    runtime: Arc<ChannelRuntime>,
    mut channel: Channel,
    mut stop_rx: watch::Receiver<bool>,
) {
    let mut cfg: FeishuCliConfig =
        serde_json::from_value(channel.config.clone()).unwrap_or_default();

    // Ensure bot_open_id is resolved so group @mention checks target only this bot.
    if cfg
        .bot_open_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .is_none()
    {
        if let Some(identity) = resolve_bot_identity(&cfg).await {
            let mut updated = false;
            if let Some(open_id) = identity.open_id {
                cfg.bot_open_id = Some(open_id.clone());
                if let Some(map) = channel.config.as_object_mut() {
                    map.insert("bot_open_id".to_string(), serde_json::Value::String(open_id));
                }
                updated = true;
            }
            if cfg
                .bot_name
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .is_none()
            {
                if let Some(app_name) = identity.app_name {
                    cfg.bot_name = Some(app_name.clone());
                    if let Some(map) = channel.config.as_object_mut() {
                        map.insert("bot_name".to_string(), serde_json::Value::String(app_name));
                    }
                    updated = true;
                }
            }
            if updated {
                info!(
                    channel = %channel.name,
                    profile = %cfg.profile,
                    bot_open_id = ?cfg.bot_open_id,
                    "resolved Feishu bot identity for group @mention filtering"
                );
            }
        }
    }

    let bot_identity = Arc::new(RwLock::new(BotIdentity {
        open_id: cfg.bot_open_id.clone(),
        app_name: cfg.bot_name.clone(),
    }));

    loop {
        if *stop_rx.borrow() {
            break;
        }
        let mut cmd = build_consume_command(&cfg);

        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(e) => {
                warn!(channel = %channel.name, cli = %cfg.cli_path, error = %e, "failed to spawn lark-cli");
                let _ = runtime.store.update_channel_config_and_status(
                    &channel.id,
                    &channel.config,
                    &format!("error: {e}"),
                );
                tokio::select! {
                    _ = stop_rx.changed() => break,
                    _ = tokio::time::sleep(Duration::from_secs(10)) => continue,
                }
            }
        };

        // Hold the write end of stdin for the lifetime of the consumer so it does not receive EOF.
        let mut child_stdin = child.stdin.take();

        let _ = runtime.store.update_channel_config_and_status(
            &channel.id,
            &channel.config,
            "connecting",
        );

        let Some(stdout) = child.stdout.take() else {
            shutdown_consumer(&mut child, child_stdin.take()).await;
            continue;
        };
        let marked_connected = Arc::new(AtomicBool::new(false));
        let stderr_task = child.stderr.take().map(|stderr| {
            let rt_err = Arc::clone(&runtime);
            let ch_id = channel.id.clone();
            let ch_cfg = channel.config.clone();
            let ch_name = channel.name.clone();
            let profile = cfg.profile.clone();
            let marked_connected_err = Arc::clone(&marked_connected);
            tokio::spawn(async move {
                let mut err_lines = BufReader::new(stderr).lines();
                let mut last_line = String::new();
                while let Ok(Some(line)) = err_lines.next_line().await {
                    let trimmed = line.trim();
                    if trimmed.is_empty() {
                        continue;
                    }
                    if is_ready_stderr_line(trimmed) {
                        if !marked_connected_err.swap(true, Ordering::SeqCst) {
                            let _ = rt_err.store.update_channel_config_and_status(
                                &ch_id,
                                &ch_cfg,
                                "connected",
                            );
                            info!(channel = %ch_name, profile = %profile, "Feishu CLI event stream connected");
                        }
                    } else {
                        last_line = trimmed.to_string();
                    }
                }
                last_line
            })
        });

        let mut lines = BufReader::new(stdout).lines();
        let connected_timer = tokio::time::sleep(Duration::from_millis(1500));
        tokio::pin!(connected_timer);
        let mut fallback_timer_done = false;

        loop {
            tokio::select! {
                _ = stop_rx.changed() => {
                    if *stop_rx.borrow() {
                        shutdown_consumer(&mut child, child_stdin.take()).await;
                        return;
                    }
                }
                _ = &mut connected_timer, if !fallback_timer_done => {
                    fallback_timer_done = true;
                    if !marked_connected.swap(true, Ordering::SeqCst) {
                        let _ = runtime.store.update_channel_config_and_status(
                            &channel.id,
                            &channel.config,
                            "connected",
                        );
                        info!(channel = %channel.name, profile = %cfg.profile, "Feishu CLI event stream connected");
                    }
                }
                line_res = lines.next_line() => {
                    match line_res {
                        Ok(Some(line)) => {
                            if !marked_connected.swap(true, Ordering::SeqCst) {
                                let _ = runtime.store.update_channel_config_and_status(
                                    &channel.id,
                                    &channel.config,
                                    "connected",
                                );
                                info!(channel = %channel.name, profile = %cfg.profile, "Feishu CLI event stream connected");
                            }
                            let trimmed = line.trim();
                            if trimmed.is_empty() || !trimmed.starts_with('{') {
                                continue;
                            }
                            if let Ok(event_json) = serde_json::from_str::<serde_json::Value>(trimmed) {
                                let rt = Arc::clone(&runtime);
                                let ch = channel.clone();
                                let cfg_clone = cfg.clone();
                                let identity_clone = Arc::clone(&bot_identity);
                                tokio::spawn(async move {
                                    if let Err(e) = handle_feishu_event(
                                        rt,
                                        ch,
                                        cfg_clone,
                                        identity_clone,
                                        event_json,
                                    )
                                    .await
                                    {
                                        warn!(error = %e, "failed to process Feishu CLI event");
                                    }
                                });
                            }
                        }
                        Ok(None) | Err(_) => break,
                    }
                }
            }
        }

        drop(child_stdin.take());
        let exit_status = child.wait().await.ok();
        let last_stderr = match stderr_task {
            Some(handle) => handle.await.unwrap_or_default(),
            None => String::new(),
        };
        if *stop_rx.borrow() {
            break;
        }
        let next_status = if exit_status.map(|s| !s.success()).unwrap_or(false)
            && !last_stderr.is_empty()
        {
            let clipped: String = last_stderr.chars().take(180).collect();
            warn!(channel = %channel.name, profile = %cfg.profile, error = %clipped, "lark-cli event stream exited with error");
            format!("error: {clipped}")
        } else {
            "reconnecting".to_string()
        };
        let _ = runtime.store.update_channel_config_and_status(
            &channel.id,
            &channel.config,
            &next_status,
        );
        tokio::select! {
            _ = stop_rx.changed() => break,
            _ = tokio::time::sleep(Duration::from_secs(5)) => {}
        }
    }
}

async fn handle_feishu_event(
    runtime: Arc<ChannelRuntime>,
    mut channel: Channel,
    mut cfg: FeishuCliConfig,
    bot_identity: Arc<RwLock<BotIdentity>>,
    ev: serde_json::Value,
) -> Result<()> {
    // Support both flat event objects and Lark v2 envelope (`event.message`).
    let msg = ev
        .get("event")
        .and_then(|e| e.get("message"))
        .unwrap_or(&ev);
    let sender = ev
        .get("event")
        .and_then(|e| e.get("sender"))
        .and_then(|s| s.get("sender_id"))
        .and_then(|id| id.get("open_id"))
        .and_then(|v| v.as_str())
        .or_else(|| ev.get("sender_id").and_then(|v| v.as_str()))
        .unwrap_or("unknown");

    let message_id = msg
        .get("message_id")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let chat_id = msg.get("chat_id").and_then(|v| v.as_str()).unwrap_or("");
    let chat_type = msg.get("chat_type").and_then(|v| v.as_str()).unwrap_or("p2p");
    if message_id.is_empty() || chat_id.is_empty() {
        return Ok(());
    }

    let mut cached_identity = bot_identity.read().await.clone();
    if let Some(bot_id) = cached_identity.open_id.as_deref() {
        if !bot_id.is_empty() && sender == bot_id {
            return Ok(());
        }
    }

    // In group chats, honor group_enabled and group_mention_only policies.
    if chat_type == "group" {
        if !cfg.group_enabled {
            return Ok(());
        }
        if cfg.group_mention_only {
            let mentions = msg.get("mentions").and_then(|v| v.as_array());
            if mentions.map(|m| m.is_empty()).unwrap_or(true) {
                return Ok(());
            }

            // Lazily resolve bot_open_id if startup lookup missed it so we never
            // confuse mentions of other group members with this bot.
            if cached_identity
                .open_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .is_none()
            {
                if let Some(live) = resolve_bot_identity(&cfg).await {
                    let mut guard = bot_identity.write().await;
                    let mut persist = false;
                    if let Some(open_id) = live.open_id {
                        guard.open_id = Some(open_id.clone());
                        cfg.bot_open_id = Some(open_id.clone());
                        if let Some(map) = channel.config.as_object_mut() {
                            map.insert(
                                "bot_open_id".to_string(),
                                serde_json::Value::String(open_id),
                            );
                        }
                        persist = true;
                    }
                    if guard.app_name.is_none() {
                        if let Some(app_name) = live.app_name {
                            guard.app_name = Some(app_name.clone());
                            cfg.bot_name = Some(app_name.clone());
                            if let Some(map) = channel.config.as_object_mut() {
                                map.insert(
                                    "bot_name".to_string(),
                                    serde_json::Value::String(app_name),
                                );
                            }
                            persist = true;
                        }
                    }
                    cached_identity = guard.clone();
                    drop(guard);
                    if persist {
                        let _ = runtime.store.update_channel_config_and_status(
                            &channel.id,
                            &channel.config,
                            "connected",
                        );
                    }
                }
            }

            if !is_bot_mentioned(
                mentions,
                cached_identity.open_id.as_deref(),
                cached_identity.app_name.as_deref(),
            ) {
                return Ok(());
            }
        }
    }

    let raw_content = msg.get("content").and_then(|v| v.as_str()).unwrap_or("");
    let text = extract_feishu_text(raw_content, msg.get("mentions").and_then(|v| v.as_array()));
    if text.is_empty() {
        return Ok(());
    }

    // Topic-scoped automatic session isolation:
    // Every top-level message opens a new isolated session anchored at `root_id` (or `message_id`),
    // while replies inside the topic share both root and thread aliases.
    let root_id = msg
        .get("root_id")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(message_id);
    let thread_id = msg
        .get("thread_id")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty());

    let primary_key = SessionKey::feishu(&cfg.profile, chat_type, chat_id, root_id);
    let mut aliases = Vec::new();
    if let Some(tid) = thread_id {
        aliases.push(SessionKey::feishu_thread_alias(
            &cfg.profile,
            chat_type,
            chat_id,
            tid,
        ));
    }

    let reply_anchor = root_id;
    let env = InboundEnvelope {
        channel_id: channel.id.clone(),
        channel_kind: ChannelKind::FeishuCli,
        agent_id: channel.agent_id.clone(),
        route_key: primary_key,
        route_aliases: aliases,
        reply_target: serde_json::json!({
            "chat_id": chat_id,
            "chat_type": chat_type,
            "message_id": message_id,
            "root_id": root_id,
            "thread_id": thread_id,
        }),
        sender_id: sender.to_string(),
        text,
        default_target_id: channel.default_target_id.clone(),
        default_executor: channel.default_executor.clone(),
    };

    // Acknowledge receipt with an `OnIt` reaction when possible, then remove it
    // once execution finishes before marking the message `DONE`.
    let on_it_reaction_id = add_reaction(&cfg, message_id, "OnIt")
        .await
        .ok()
        .flatten();

    let is_prompt = matches!(BotCommand::parse(&env.text), BotCommand::Prompt(_));
    let reply_result = if is_prompt {
        match FeishuStreamingCardSession::start(&cfg, reply_anchor).await {
            Ok(session) => {
                let on_stream = session.event_callback();
                let reply = match runtime.handle_inbound_streaming(env, on_stream).await {
                    Ok(r) => r,
                    Err(e) => format!("Error: {e}"),
                };
                session.finish(reply_anchor, &reply).await
            }
            Err(err) => {
                warn!(
                    profile = %cfg.profile,
                    error = %err,
                    "Feishu CardKit streaming card setup failed; falling back to static Markdown card"
                );
                let reply = match runtime.handle_inbound(env).await {
                    Ok(r) => r,
                    Err(e) => format!("Error: {e}"),
                };
                reply_in_thread(&cfg, reply_anchor, &reply).await
            }
        }
    } else {
        let reply = match runtime.handle_inbound(env).await {
            Ok(r) => r,
            Err(e) => format!("Error: {e}"),
        };
        reply_in_thread(&cfg, reply_anchor, &reply).await
    };

    if let Some(reaction_id) = on_it_reaction_id.as_deref() {
        let _ = delete_reaction(&cfg, message_id, reaction_id).await;
    }
    if reply_result.is_ok() {
        let _ = add_reaction(&cfg, message_id, "DONE").await;
    }
    reply_result
}

/// Proactively push an approval prompt or completion summary into an existing Feishu thread.
pub async fn push_notification(
    channel: &Channel,
    anchor_message_id: &str,
    text: &str,
) -> Result<()> {
    let cfg: FeishuCliConfig = serde_json::from_value(channel.config.clone()).unwrap_or_default();
    reply_in_thread(&cfg, anchor_message_id, text).await
}

/// Proactively send a new message to a Feishu group (`chat_id`) or user (`open_id`).
pub async fn send_message(
    channel: &Channel,
    target_id: &str,
    target_type: &str,
    text: &str,
) -> Result<()> {
    let cfg: FeishuCliConfig = serde_json::from_value(channel.config.clone()).unwrap_or_default();
    let receive_type = match target_type {
        "p2p" | "user" | "open_id" => "open_id",
        _ => "chat_id",
    };
    let mut cmd = Command::new(&cfg.cli_path);
    configure_lark_cmd(&mut cmd, &cfg.cli_path);
    cmd.args([
        "im",
        "+messages-send",
        "--as",
        "bot",
        "--profile",
        &cfg.profile,
        "--receive-id-type",
        receive_type,
        "--receive-id",
        target_id,
        &format!("--text={text}"),
    ]);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let out = tokio::time::timeout(Duration::from_secs(20), cmd.output()).await??;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        anyhow::bail!("lark-cli send failed: {}", stderr.trim());
    }
    Ok(())
}

async fn add_reaction(
    cfg: &FeishuCliConfig,
    message_id: &str,
    emoji: &str,
) -> Result<Option<String>> {
    let mut cmd = Command::new(&cfg.cli_path);
    configure_lark_cmd(&mut cmd, &cfg.cli_path);
    let params_json = serde_json::json!({ "message_id": message_id }).to_string();
    let data_json = serde_json::json!({ "reaction_type": { "emoji_type": emoji } }).to_string();
    cmd.args([
        "im",
        "reactions",
        "create",
        "--as",
        "bot",
        "--profile",
        &cfg.profile,
        "--params",
        &params_json,
        "--data",
        &data_json,
    ]);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let Ok(Ok(out)) = tokio::time::timeout(Duration::from_secs(8), cmd.output()).await else {
        return Ok(None);
    };
    if !out.status.success() {
        return Ok(None);
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    Ok(extract_reaction_id(&stdout))
}

async fn delete_reaction(
    cfg: &FeishuCliConfig,
    message_id: &str,
    reaction_id: &str,
) -> Result<()> {
    let mut cmd = Command::new(&cfg.cli_path);
    configure_lark_cmd(&mut cmd, &cfg.cli_path);
    let params_json = serde_json::json!({
        "message_id": message_id,
        "reaction_id": reaction_id,
    })
    .to_string();
    cmd.args([
        "im",
        "reactions",
        "delete",
        "--as",
        "bot",
        "--profile",
        &cfg.profile,
        "--params",
        &params_json,
    ]);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let _ = tokio::time::timeout(Duration::from_secs(8), cmd.output()).await;
    Ok(())
}

fn extract_reaction_id(stdout: &str) -> Option<String> {
    fn from_value(v: &serde_json::Value) -> Option<String> {
        v.get("reaction_id")
            .and_then(|s| s.as_str())
            .or_else(|| {
                v.get("data")
                    .and_then(|d| d.get("reaction_id"))
                    .and_then(|s| s.as_str())
            })
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
    }

    let trimmed = stdout.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Ok(v) = serde_json::from_str::<serde_json::Value>(trimmed) {
        if let Some(id) = from_value(&v) {
            return Some(id);
        }
    }
    for line in trimmed.lines().rev() {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(line.trim()) {
            if let Some(id) = from_value(&v) {
                return Some(id);
            }
        }
    }
    None
}

fn build_card_summary(text: &str) -> String {
    let collapsed = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let cleaned = collapsed
        .trim_start_matches(['#', '>', '*', '-', '_', '`', ' '])
        .trim();
    if cleaned.is_empty() {
        return "Reply".to_string();
    }
    let mut chars = cleaned.chars();
    let preview: String = chars.by_ref().take(CARDKIT_SUMMARY_MAX_CHARS).collect();
    if chars.next().is_some() {
        format!("{preview}…")
    } else {
        preview
    }
}

fn build_collapsible_steps_panel(
    header_title: &str,
    steps_markdown: &str,
    expanded: bool,
) -> serde_json::Value {
    serde_json::json!({
        "tag": "collapsible_panel",
        "element_id": CARDKIT_STEPS_PANEL_ID,
        "direction": "vertical",
        "vertical_spacing": "4px",
        "expanded": expanded,
        "background_color": "grey",
        "header": {
            "title": {
                "tag": "markdown",
                "content": header_title,
            },
            "background_color": "grey",
            "vertical_align": "center",
            "padding": "4px 8px 4px 8px",
            "icon": {
                "tag": "standard_icon",
                "token": "down-round_outlined",
                "color": "grey",
                "size": "14px 14px",
            },
            "icon_position": "follow_text",
            "icon_expanded_angle": -180,
        },
        "border": {
            "color": "grey",
            "corner_radius": "6px",
        },
        "padding": "6px 10px 6px 10px",
        "elements": [
            {
                "tag": "markdown",
                "element_id": CARDKIT_STEPS_ELEMENT_ID,
                "content": steps_markdown,
            }
        ],
    })
}

fn build_streaming_card_json(initial_content: &str) -> serde_json::Value {
    serde_json::json!({
        "schema": "2.0",
        "config": {
            "streaming_mode": true,
            "update_multi": true,
            "width_mode": "fill",
            "summary": {
                "content": CARDKIT_GENERATING_SUMMARY,
            },
            "streaming_config": {
                "print_frequency_ms": {
                    "default": 50,
                    "android": 50,
                    "ios": 50,
                    "pc": 50,
                },
                "print_step": {
                    "default": 2,
                    "android": 2,
                    "ios": 2,
                    "pc": 2,
                },
                "print_strategy": "fast",
            },
        },
        "body": {
            "elements": [
                build_collapsible_steps_panel(
                    "**执行过程**",
                    CARDKIT_INITIAL_STEPS_CONTENT,
                    false,
                ),
                {
                    "tag": "markdown",
                    "element_id": CARDKIT_STREAM_ELEMENT_ID,
                    "content": initial_content,
                }
            ],
        },
    })
}

fn build_final_card_json(
    steps_header: Option<&str>,
    steps_markdown: Option<&str>,
    markdown: &str,
) -> serde_json::Value {
    let mut elements = Vec::with_capacity(2);
    if let (Some(header), Some(steps_md)) = (steps_header, steps_markdown) {
        if !steps_md.trim().is_empty() {
            elements.push(build_collapsible_steps_panel(header, steps_md, false));
        }
    }
    elements.push(serde_json::json!({
        "tag": "markdown",
        "element_id": CARDKIT_STREAM_ELEMENT_ID,
        "content": markdown,
    }));
    serde_json::json!({
        "schema": "2.0",
        "config": {
            "streaming_mode": false,
            "update_multi": true,
            "width_mode": "fill",
            "summary": {
                "content": build_card_summary(markdown),
            },
        },
        "body": {
            "elements": elements,
        },
    })
}

fn build_static_markdown_card_json(markdown: &str) -> serde_json::Value {
    serde_json::json!({
        "schema": "2.0",
        "config": {
            "update_multi": true,
            "width_mode": "fill",
            "summary": {
                "content": build_card_summary(markdown),
            },
        },
        "body": {
            "elements": [
                {
                    "tag": "markdown",
                    "content": markdown,
                }
            ],
        },
    })
}

fn build_close_streaming_settings_payload(
    final_summary: &str,
    sequence: i32,
    uuid: &str,
) -> serde_json::Value {
    let settings_json = serde_json::json!({
        "config": {
            "streaming_mode": false,
            "summary": {
                "content": build_card_summary(final_summary),
            },
        }
    })
    .to_string();
    serde_json::json!({
        "settings": settings_json,
        "sequence": sequence,
        "uuid": uuid,
    })
}

fn floor_char_boundary(s: &str, max_bytes: usize) -> usize {
    if max_bytes >= s.len() {
        return s.len();
    }
    let mut idx = max_bytes;
    while idx > 0 && !s.is_char_boundary(idx) {
        idx -= 1;
    }
    idx
}

fn truncate_streaming_markdown(text: &str, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text.to_string();
    }
    let suffix = "\n\n*(Streaming continues…)*";
    let budget = max_bytes.saturating_sub(suffix.len());
    let cut = floor_char_boundary(text, budget);
    format!("{}{}", &text[..cut], suffix)
}

fn split_markdown_chunks(text: &str, max_bytes: usize) -> Vec<String> {
    if text.is_empty() || max_bytes == 0 {
        return vec![text.to_string()];
    }
    if text.len() <= max_bytes {
        return vec![text.to_string()];
    }
    let mut chunks = Vec::new();
    let mut remaining = text;
    while !remaining.is_empty() {
        if remaining.len() <= max_bytes {
            chunks.push(remaining.to_string());
            break;
        }
        let hard_cut = floor_char_boundary(remaining, max_bytes);
        let candidate = &remaining[..hard_cut];
        let min_preferred = hard_cut / 2;
        let split_at = candidate
            .rfind("\n\n")
            .filter(|&pos| pos >= min_preferred)
            .or_else(|| candidate.rfind('\n').filter(|&pos| pos >= min_preferred))
            .unwrap_or(hard_cut);
        let split_at = if split_at == 0 { hard_cut } else { split_at };
        let piece = remaining[..split_at].trim_end_matches('\n');
        if !piece.is_empty() {
            chunks.push(piece.to_string());
        }
        remaining = remaining[split_at..].trim_start_matches('\n');
    }
    if chunks.is_empty() {
        chunks.push(text.to_string());
    }
    chunks
}

fn parse_lark_json_value(stdout: &str) -> Option<serde_json::Value> {
    let trimmed = stdout.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Ok(v) = serde_json::from_str::<serde_json::Value>(trimmed) {
        return Some(v);
    }
    if let Some(start) = trimmed.find('{') {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&trimmed[start..]) {
            return Some(v);
        }
    }
    for line in trimmed.lines().rev() {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(line.trim()) {
            return Some(v);
        }
    }
    None
}

fn check_lark_api_response(stdout: &str) -> Result<Option<serde_json::Value>> {
    let Some(v) = parse_lark_json_value(stdout) else {
        return Ok(None);
    };
    if v.get("ok").and_then(|b| b.as_bool()) == Some(false) {
        let message = v
            .get("error")
            .and_then(|e| e.get("message").and_then(|m| m.as_str()))
            .or_else(|| v.get("msg").and_then(|m| m.as_str()))
            .unwrap_or("unknown lark-cli error");
        anyhow::bail!("lark-cli API error: {message}");
    }
    if let Some(code) = v.get("code").and_then(|c| c.as_i64()) {
        if code != 0 {
            let msg = v
                .get("msg")
                .and_then(|m| m.as_str())
                .unwrap_or("unknown Feishu error");
            anyhow::bail!("Feishu API error {code}: {msg}");
        }
    }
    Ok(Some(v))
}

fn extract_card_id(stdout: &str) -> Option<String> {
    let v = parse_lark_json_value(stdout)?;
    v.get("card_id")
        .and_then(|s| s.as_str())
        .or_else(|| {
            v.get("data")
                .and_then(|d| d.get("card_id"))
                .and_then(|s| s.as_str())
        })
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
}

async fn run_lark_cli_with_stdin(
    cfg: &FeishuCliConfig,
    args: &[&str],
    stdin_payload: &[u8],
    timeout: Duration,
) -> Result<String> {
    let mut cmd = Command::new(&cfg.cli_path);
    configure_lark_cmd(&mut cmd, &cfg.cli_path);
    cmd.args(args);
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    let mut child = cmd.spawn()?;
    if let Some(mut stdin) = child.stdin.take() {
        let write_result = tokio::time::timeout(timeout, async {
            stdin.write_all(stdin_payload).await?;
            stdin.shutdown().await
        })
        .await;
        match write_result {
            Ok(Ok(())) => {}
            Ok(Err(err)) if err.kind() == std::io::ErrorKind::BrokenPipe => {}
            Ok(Err(err)) => return Err(err.into()),
            Err(elapsed) => return Err(elapsed.into()),
        }
    }

    let out = tokio::time::timeout(timeout, child.wait_with_output()).await??;
    let stdout = String::from_utf8_lossy(&out.stdout).to_string();
    let stderr = String::from_utf8_lossy(&out.stderr).to_string();
    if !out.status.success() {
        let detail = if !stderr.trim().is_empty() {
            stderr.trim().to_string()
        } else if !stdout.trim().is_empty() {
            stdout.trim().to_string()
        } else {
            format!("exit status {}", out.status)
        };
        anyhow::bail!("lark-cli command failed: {detail}");
    }
    let _ = check_lark_api_response(&stdout)?;
    Ok(stdout)
}

async fn create_streaming_card(cfg: &FeishuCliConfig, initial_content: &str) -> Result<String> {
    let card_json = build_streaming_card_json(initial_content).to_string();
    let body = serde_json::json!({
        "type": "card_json",
        "data": card_json,
    })
    .to_string();
    let stdout = run_lark_cli_with_stdin(
        cfg,
        &[
            "api",
            "POST",
            "/open-apis/cardkit/v1/cards",
            "--as",
            "bot",
            "--profile",
            &cfg.profile,
            "--data",
            "-",
        ],
        body.as_bytes(),
        Duration::from_secs(15),
    )
    .await?;
    extract_card_id(&stdout)
        .ok_or_else(|| anyhow::anyhow!("Feishu CardKit response missing card_id"))
}

async fn reply_in_thread_interactive_raw(
    cfg: &FeishuCliConfig,
    anchor_message_id: &str,
    content_json: &str,
) -> Result<()> {
    let _ = run_lark_cli_with_stdin(
        cfg,
        &[
            "im",
            "+messages-reply",
            "--as",
            "bot",
            "--profile",
            &cfg.profile,
            "--message-id",
            anchor_message_id,
            "--reply-in-thread",
            "--msg-type",
            "interactive",
            "--content",
            "-",
        ],
        content_json.as_bytes(),
        Duration::from_secs(20),
    )
    .await?;
    Ok(())
}

async fn update_streaming_element_content(
    cfg: &FeishuCliConfig,
    card_id: &str,
    element_id: &str,
    content: &str,
    sequence: i32,
) -> Result<()> {
    let path = format!("/open-apis/cardkit/v1/cards/{card_id}/elements/{element_id}/content");
    let body = serde_json::json!({
        "content": content,
        "sequence": sequence,
        "uuid": Uuid::new_v4().to_string(),
    })
    .to_string();
    let _ = run_lark_cli_with_stdin(
        cfg,
        &[
            "api",
            "PUT",
            &path,
            "--as",
            "bot",
            "--profile",
            &cfg.profile,
            "--data",
            "-",
        ],
        body.as_bytes(),
        Duration::from_secs(15),
    )
    .await?;
    Ok(())
}

async fn update_full_card(
    cfg: &FeishuCliConfig,
    card_id: &str,
    card_json: &serde_json::Value,
    sequence: i32,
) -> Result<()> {
    let path = format!("/open-apis/cardkit/v1/cards/{card_id}");
    let body = serde_json::json!({
        "card": {
            "type": "card_json",
            "data": card_json.to_string(),
        },
        "sequence": sequence,
        "uuid": Uuid::new_v4().to_string(),
    })
    .to_string();
    let _ = run_lark_cli_with_stdin(
        cfg,
        &[
            "api",
            "PUT",
            &path,
            "--as",
            "bot",
            "--profile",
            &cfg.profile,
            "--data",
            "-",
        ],
        body.as_bytes(),
        Duration::from_secs(15),
    )
    .await?;
    Ok(())
}

fn is_cardkit_streaming_closed_error(err: &anyhow::Error) -> bool {
    let msg = err.to_string();
    msg.contains("300309")
        || msg.contains("200850")
        || msg.contains("streaming mode is closed")
        || msg.contains("card streaming timeout")
}

async fn close_streaming_card(
    cfg: &FeishuCliConfig,
    card_id: &str,
    final_summary: &str,
    sequence: i32,
) -> Result<()> {
    let path = format!("/open-apis/cardkit/v1/cards/{card_id}/settings");
    let body = build_close_streaming_settings_payload(
        final_summary,
        sequence,
        &Uuid::new_v4().to_string(),
    )
    .to_string();
    let _ = run_lark_cli_with_stdin(
        cfg,
        &[
            "api",
            "PATCH",
            &path,
            "--as",
            "bot",
            "--profile",
            &cfg.profile,
            "--data",
            "-",
        ],
        body.as_bytes(),
        Duration::from_secs(15),
    )
    .await?;
    Ok(())
}

fn is_thinking_activity_name(name: &str) -> bool {
    name.eq_ignore_ascii_case("__thinking__")
        || name.eq_ignore_ascii_case("thinking")
        || name.eq_ignore_ascii_case("reasoning")
}

fn collapse_single_line_clipped(raw: &str, max_chars: usize) -> String {
    let collapsed = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    let sanitized = collapsed.replace('`', "'");
    let mut chars = sanitized.chars();
    let preview: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        format!("{preview}…")
    } else {
        preview
    }
}

fn summarize_activity_input(raw_input: &str, is_thinking: bool) -> Option<String> {
    let trimmed = raw_input.trim();
    if trimmed.is_empty() || trimmed == "{}" {
        return None;
    }
    if is_thinking {
        let preview = collapse_single_line_clipped(trimmed, 160);
        return if preview.is_empty() {
            None
        } else {
            Some(preview)
        };
    }

    if trimmed.starts_with('{') {
        if let Ok(serde_json::Value::Object(map)) = serde_json::from_str::<serde_json::Value>(trimmed)
        {
            for key in [
                "command",
                "cmd",
                "file_path",
                "path",
                "pattern",
                "query",
                "url",
                "prompt",
                "description",
                "tool",
                "target",
            ] {
                if let Some(val) = map.get(key).and_then(|v| v.as_str()) {
                    let preview = collapse_single_line_clipped(val, 140);
                    if !preview.is_empty() {
                        return Some(preview);
                    }
                }
            }
            let mut pairs = Vec::new();
            for (k, v) in map.iter().take(3) {
                let rendered = match v {
                    serde_json::Value::String(s) => collapse_single_line_clipped(s, 48),
                    serde_json::Value::Number(n) => n.to_string(),
                    serde_json::Value::Bool(b) => b.to_string(),
                    _ => continue,
                };
                if !rendered.is_empty() {
                    pairs.push(format!("{k}={rendered}"));
                }
            }
            if !pairs.is_empty() {
                return Some(collapse_single_line_clipped(&pairs.join(", "), 140));
            }
        }
    }

    let preview = collapse_single_line_clipped(trimmed, 140);
    if preview.is_empty() {
        None
    } else {
        Some(preview)
    }
}

fn summarize_activity_output(raw_output: &str) -> Option<String> {
    let lines: Vec<String> = raw_output
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .take(3)
        .map(|line| collapse_single_line_clipped(line, 120))
        .collect();
    if lines.is_empty() {
        return None;
    }
    let joined = lines.join(" | ");
    let clipped = collapse_single_line_clipped(&joined, 220);
    if clipped.is_empty() {
        None
    } else {
        Some(clipped)
    }
}

fn format_elapsed_brief(elapsed: Duration) -> String {
    let secs = elapsed.as_secs();
    if secs < 60 {
        format!("{secs}s")
    } else {
        let mins = secs / 60;
        let rem = secs % 60;
        if rem == 0 {
            format!("{mins}m")
        } else {
            format!("{mins}m {rem}s")
        }
    }
}

#[derive(Debug, Clone)]
struct RecordedCardStep {
    id: String,
    name: String,
    is_thinking: bool,
    input_summary: Option<String>,
    output_summary: Option<String>,
    status: String,
}

#[derive(Debug)]
struct StreamingCardState {
    accumulated: String,
    status_line: Option<String>,
    steps: Vec<RecordedCardStep>,
    started_at: Instant,
}

impl Default for StreamingCardState {
    fn default() -> Self {
        Self {
            accumulated: String::new(),
            status_line: None,
            steps: Vec::new(),
            started_at: Instant::now(),
        }
    }
}

impl StreamingCardState {
    fn render_markdown(&self) -> String {
        if !self.accumulated.is_empty() {
            truncate_streaming_markdown(&self.accumulated, CARDKIT_MARKDOWN_MAX_BYTES)
        } else if let Some(status) = self.status_line.as_deref() {
            format!("*{status}*")
        } else {
            CARDKIT_INITIAL_CONTENT.to_string()
        }
    }

    fn render_steps_markdown(&self) -> Option<String> {
        if self.steps.is_empty() {
            return None;
        }
        let total = self.steps.len();
        let mut lines = Vec::new();
        let emit_step = |index_1based: usize, step: &RecordedCardStep, out: &mut Vec<String>| {
            let icon = if step.is_thinking {
                "💭"
            } else if step.status.eq_ignore_ascii_case("running") {
                "🔄"
            } else if step.status.eq_ignore_ascii_case("error")
                || step.status.eq_ignore_ascii_case("failed")
            {
                "❌"
            } else {
                "✅"
            };
            if step.is_thinking {
                if let Some(ref preview) = step.input_summary {
                    out.push(format!("{index_1based}. {icon} **Thinking**: {preview}"));
                } else {
                    out.push(format!("{index_1based}. {icon} **Thinking…**"));
                }
            } else {
                let head = if let Some(ref input) = step.input_summary {
                    format!("{index_1based}. {icon} **{}** `{input}`", step.name)
                } else {
                    format!("{index_1based}. {icon} **{}**", step.name)
                };
                out.push(head);
                if let Some(ref output) = step.output_summary {
                    out.push(format!("   > {output}"));
                }
            }
        };

        if total <= CARDKIT_MAX_RECORDED_STEPS {
            for (idx, step) in self.steps.iter().enumerate() {
                emit_step(idx + 1, step, &mut lines);
            }
        } else {
            let head_count = 5;
            let tail_count = CARDKIT_MAX_RECORDED_STEPS - head_count;
            let skipped = total - head_count - tail_count;
            for (idx, step) in self.steps.iter().take(head_count).enumerate() {
                emit_step(idx + 1, step, &mut lines);
            }
            lines.push(format!("*… 已省略中间 {skipped} 步 …*"));
            for (offset, step) in self.steps.iter().skip(total - tail_count).enumerate() {
                emit_step(total - tail_count + offset + 1, step, &mut lines);
            }
        }

        let joined = lines.join("\n");
        Some(truncate_streaming_markdown(&joined, CARDKIT_STEPS_MAX_BYTES))
    }

    fn render_steps_header(&self) -> Option<String> {
        if self.steps.is_empty() {
            return None;
        }
        let tool_count = self.steps.iter().filter(|s| !s.is_thinking).count();
        let elapsed = format_elapsed_brief(self.started_at.elapsed());
        if tool_count > 0 {
            Some(format!("**执行过程** · 共 {tool_count} 步 · {elapsed}"))
        } else {
            Some(format!("**思考过程** · {elapsed}"))
        }
    }

    fn apply_event(&mut self, ev: &CoordinatorTurnStreamEvent) -> bool {
        let before_md = self.render_markdown();
        let before_steps = self.render_steps_markdown();
        match ev {
            CoordinatorTurnStreamEvent::Delta { delta, .. } => {
                if !delta.is_empty() {
                    self.accumulated.push_str(delta);
                }
            }
            CoordinatorTurnStreamEvent::Status { status, .. } => {
                if self.accumulated.is_empty() {
                    let trimmed = status.trim();
                    if !trimmed.is_empty() {
                        let clipped: String = trimmed.chars().take(120).collect();
                        self.status_line = Some(clipped);
                    }
                }
            }
            CoordinatorTurnStreamEvent::Activity { activity, .. } => {
                let name = activity.name.trim();
                if !name.is_empty() {
                    let is_thinking = is_thinking_activity_name(name);
                    let input_summary = summarize_activity_input(&activity.input, is_thinking);
                    let output_summary = activity
                        .output
                        .as_deref()
                        .and_then(summarize_activity_output);

                    if let Some(existing) = self.steps.iter_mut().find(|s| s.id == activity.id) {
                        existing.status = activity.status.clone();
                        if input_summary.is_some() {
                            existing.input_summary = input_summary.clone();
                        }
                        if output_summary.is_some() {
                            existing.output_summary = output_summary;
                        }
                    } else if !is_thinking || input_summary.is_some() {
                        self.steps.push(RecordedCardStep {
                            id: activity.id.clone(),
                            name: name.to_string(),
                            is_thinking,
                            input_summary: input_summary.clone(),
                            output_summary,
                            status: activity.status.clone(),
                        });
                    }

                    if self.accumulated.is_empty() {
                        let label = if is_thinking {
                            CARDKIT_INITIAL_CONTENT.to_string()
                        } else {
                            let step_summary = self
                                .steps
                                .iter()
                                .find(|s| s.id == activity.id)
                                .and_then(|s| s.input_summary.as_deref());
                            if activity.status.eq_ignore_ascii_case("running") {
                                if let Some(cmd) = step_summary {
                                    let short = collapse_single_line_clipped(cmd, 72);
                                    format!("Running `{name}`: `{short}`…")
                                } else {
                                    format!("Running `{name}`…")
                                }
                            } else if let Some(cmd) = step_summary {
                                let short = collapse_single_line_clipped(cmd, 72);
                                format!("Completed `{name}`: `{short}`")
                            } else {
                                format!("Completed `{name}`…")
                            }
                        };
                        self.status_line = Some(label);
                    }
                }
            }
            CoordinatorTurnStreamEvent::Reset { .. } => {
                self.accumulated.clear();
            }
            CoordinatorTurnStreamEvent::Started { .. }
            | CoordinatorTurnStreamEvent::Usage { .. } => {}
        }
        self.render_markdown() != before_md || self.render_steps_markdown() != before_steps
    }
}

#[derive(Debug, Clone)]
struct FlusherOutcome {
    sequence: i32,
    last_sent_stream: String,
    delivered_any_update: bool,
    streaming_closed: bool,
}

/// Manages a live Feishu CardKit v1 streaming Markdown card with debounced,
/// strictly-ordered `PUT` updates, a live collapsible execution steps panel,
/// and guaranteed finalization even after Feishu's 10-minute streaming cap.
struct FeishuStreamingCardSession {
    cfg: FeishuCliConfig,
    card_id: String,
    state: Arc<Mutex<StreamingCardState>>,
    notify: Arc<Notify>,
    close_tx: watch::Sender<bool>,
    flusher: Option<tokio::task::JoinHandle<FlusherOutcome>>,
}

impl FeishuStreamingCardSession {
    async fn start(cfg: &FeishuCliConfig, anchor_message_id: &str) -> Result<Self> {
        Self::start_with_interval(cfg, anchor_message_id, CARDKIT_STREAM_FLUSH_INTERVAL).await
    }

    async fn start_with_interval(
        cfg: &FeishuCliConfig,
        anchor_message_id: &str,
        flush_interval: Duration,
    ) -> Result<Self> {
        let card_id = create_streaming_card(cfg, CARDKIT_INITIAL_CONTENT).await?;
        let card_ref = serde_json::json!({
            "type": "card",
            "data": { "card_id": card_id },
        })
        .to_string();
        if let Err(err) = reply_in_thread_interactive_raw(cfg, anchor_message_id, &card_ref).await {
            // Close the orphaned card entity best-effort so it does not linger in streaming mode.
            let _ = close_streaming_card(cfg, &card_id, CARDKIT_INITIAL_CONTENT, 1).await;
            return Err(err);
        }

        let state = Arc::new(Mutex::new(StreamingCardState::default()));
        let notify = Arc::new(Notify::new());
        let (close_tx, close_rx) = watch::channel(false);
        let flusher = spawn_streaming_flusher(
            cfg.clone(),
            card_id.clone(),
            Arc::clone(&state),
            Arc::clone(&notify),
            close_rx,
            flush_interval,
        );

        Ok(Self {
            cfg: cfg.clone(),
            card_id,
            state,
            notify,
            close_tx,
            flusher: Some(flusher),
        })
    }

    fn event_callback(&self) -> impl FnMut(CoordinatorTurnStreamEvent) + Send + 'static {
        let state = Arc::clone(&self.state);
        let notify = Arc::clone(&self.notify);
        move |ev| {
            let changed = state
                .lock()
                .map(|mut guard| guard.apply_event(&ev))
                .unwrap_or(false);
            if changed {
                notify.notify_one();
            }
        }
    }

    async fn finish(mut self, anchor_message_id: &str, final_reply: &str) -> Result<()> {
        let _ = self.close_tx.send(true);
        self.notify.notify_one();

        let mut outcome = match self.flusher.take() {
            Some(handle) => handle.await.unwrap_or(FlusherOutcome {
                sequence: 0,
                last_sent_stream: CARDKIT_INITIAL_CONTENT.to_string(),
                delivered_any_update: false,
                streaming_closed: false,
            }),
            None => FlusherOutcome {
                sequence: 0,
                last_sent_stream: CARDKIT_INITIAL_CONTENT.to_string(),
                delivered_any_update: false,
                streaming_closed: false,
            },
        };

        let (steps_header, steps_markdown) = self
            .state
            .lock()
            .map(|guard| (guard.render_steps_header(), guard.render_steps_markdown()))
            .unwrap_or((None, None));
        let has_steps = steps_header.is_some() && steps_markdown.is_some();

        let normalized = if final_reply.trim().is_empty() {
            "(No response)"
        } else {
            final_reply
        };
        let chunk_limit = if has_steps {
            CARDKIT_FINAL_MARKDOWN_WITH_STEPS_MAX_BYTES
        } else {
            CARDKIT_MARKDOWN_MAX_BYTES
        };
        let chunks = split_markdown_chunks(normalized, chunk_limit);
        let first_chunk = chunks.first().map(String::as_str).unwrap_or(normalized);

        let mut final_stream_put_ok = false;
        if !outcome.streaming_closed {
            if first_chunk != outcome.last_sent_stream {
                outcome.sequence += 1;
                match update_streaming_element_content(
                    &self.cfg,
                    &self.card_id,
                    CARDKIT_STREAM_ELEMENT_ID,
                    first_chunk,
                    outcome.sequence,
                )
                .await
                {
                    Ok(()) => {
                        final_stream_put_ok = true;
                        outcome.delivered_any_update = true;
                    }
                    Err(err) => {
                        if is_cardkit_streaming_closed_error(&err) {
                            outcome.streaming_closed = true;
                        }
                        warn!(
                            profile = %self.cfg.profile,
                            card_id = %self.card_id,
                            error = %err,
                            "failed to push final Markdown content to Feishu streaming card"
                        );
                    }
                }
            } else {
                final_stream_put_ok = true;
            }
        }

        // Disable streaming_mode before full card update so CardKit transitions cleanly.
        if !outcome.streaming_closed {
            outcome.sequence += 1;
            if let Err(err) = close_streaming_card(
                &self.cfg,
                &self.card_id,
                normalized,
                outcome.sequence,
            )
            .await
            {
                warn!(
                    profile = %self.cfg.profile,
                    card_id = %self.card_id,
                    error = %err,
                    "failed to disable streaming_mode on Feishu card"
                );
            }
        }

        // Replace card JSON with the finalized structure: collapses the execution
        // steps panel with the final step count & duration (or removes the empty
        // panel when no tools ran) and delivers the final text even if Feishu
        // auto-closed streaming_mode after 10 minutes.
        let final_card_json = build_final_card_json(
            steps_header.as_deref(),
            steps_markdown.as_deref(),
            first_chunk,
        );
        outcome.sequence += 1;
        let full_update_ok = match update_full_card(
            &self.cfg,
            &self.card_id,
            &final_card_json,
            outcome.sequence,
        )
        .await
        {
            Ok(()) => true,
            Err(err) => {
                warn!(
                    profile = %self.cfg.profile,
                    card_id = %self.card_id,
                    error = %err,
                    "failed to apply finalized CardKit JSON update"
                );
                false
            }
        };

        // Never drop the final answer if both streaming PUT and full-card PUT failed
        // (for instance after Feishu's 10-minute streaming expiration).
        if !full_update_ok && !final_stream_put_ok {
            let static_json = final_card_json.to_string();
            if let Err(err) =
                reply_in_thread_interactive_raw(&self.cfg, anchor_message_id, &static_json).await
            {
                warn!(
                    profile = %self.cfg.profile,
                    error = %err,
                    "fallback static card reply failed; falling back to plain text"
                );
                reply_in_thread(&self.cfg, anchor_message_id, first_chunk).await?;
            }
        }

        for overflow in chunks.iter().skip(1) {
            reply_in_thread(&self.cfg, anchor_message_id, overflow).await?;
        }
        Ok(())
    }
}

impl Drop for FeishuStreamingCardSession {
    fn drop(&mut self) {
        let _ = self.close_tx.send(true);
        self.notify.notify_one();
        if let Some(handle) = self.flusher.take() {
            handle.abort();
        }
    }
}

fn spawn_streaming_flusher(
    cfg: FeishuCliConfig,
    card_id: String,
    state: Arc<Mutex<StreamingCardState>>,
    notify: Arc<Notify>,
    mut close_rx: watch::Receiver<bool>,
    flush_interval: Duration,
) -> tokio::task::JoinHandle<FlusherOutcome> {
    tokio::spawn(async move {
        let mut sequence: i32 = 0;
        let mut last_sent_stream = CARDKIT_INITIAL_CONTENT.to_string();
        let mut last_sent_steps = CARDKIT_INITIAL_STEPS_CONTENT.to_string();
        let mut delivered_any_update = false;
        let mut streaming_closed = false;
        let mut last_flush_at: Option<Instant> = None;

        loop {
            if *close_rx.borrow() || streaming_closed {
                break;
            }
            tokio::select! {
                _ = close_rx.changed() => {
                    if *close_rx.borrow() {
                        break;
                    }
                }
                _ = notify.notified() => {}
            }
            if *close_rx.borrow() || streaming_closed {
                break;
            }

            if let Some(prev) = last_flush_at {
                let elapsed = prev.elapsed();
                if elapsed < flush_interval {
                    let wait = flush_interval - elapsed;
                    tokio::select! {
                        _ = close_rx.changed() => {
                            if *close_rx.borrow() {
                                break;
                            }
                        }
                        _ = tokio::time::sleep(wait) => {}
                    }
                }
            }
            if *close_rx.borrow() || streaming_closed {
                break;
            }

            let (desired_stream, desired_steps) = state
                .lock()
                .map(|guard| (guard.render_markdown(), guard.render_steps_markdown()))
                .unwrap_or_else(|_| (last_sent_stream.clone(), None));

            if let Some(steps_md) = desired_steps {
                if steps_md != last_sent_steps {
                    sequence += 1;
                    match update_streaming_element_content(
                        &cfg,
                        &card_id,
                        CARDKIT_STEPS_ELEMENT_ID,
                        &steps_md,
                        sequence,
                    )
                    .await
                    {
                        Ok(()) => {
                            last_sent_steps = steps_md;
                            delivered_any_update = true;
                        }
                        Err(err) => {
                            if is_cardkit_streaming_closed_error(&err) {
                                streaming_closed = true;
                            }
                            warn!(
                                profile = %cfg.profile,
                                card_id = %card_id,
                                sequence,
                                error = %err,
                                "Feishu CardKit streaming steps update failed"
                            );
                        }
                    }
                    last_flush_at = Some(Instant::now());
                    if streaming_closed {
                        break;
                    }
                }
            }

            if desired_stream != last_sent_stream {
                sequence += 1;
                match update_streaming_element_content(
                    &cfg,
                    &card_id,
                    CARDKIT_STREAM_ELEMENT_ID,
                    &desired_stream,
                    sequence,
                )
                .await
                {
                    Ok(()) => {
                        last_sent_stream = desired_stream;
                        delivered_any_update = true;
                    }
                    Err(err) => {
                        if is_cardkit_streaming_closed_error(&err) {
                            streaming_closed = true;
                        }
                        warn!(
                            profile = %cfg.profile,
                            card_id = %card_id,
                            sequence,
                            error = %err,
                            "Feishu CardKit streaming content update failed"
                        );
                    }
                }
                last_flush_at = Some(Instant::now());
            }
        }

        FlusherOutcome {
            sequence,
            last_sent_stream,
            delivered_any_update,
            streaming_closed,
        }
    })
}

async fn reply_in_thread_plain_text(
    cfg: &FeishuCliConfig,
    anchor_message_id: &str,
    text: &str,
) -> Result<()> {
    let _ = run_lark_cli_with_stdin(
        cfg,
        &[
            "im",
            "+messages-reply",
            "--as",
            "bot",
            "--profile",
            &cfg.profile,
            "--message-id",
            anchor_message_id,
            "--reply-in-thread",
            "--text",
            "-",
        ],
        text.as_bytes(),
        Duration::from_secs(20),
    )
    .await?;
    Ok(())
}

async fn reply_in_thread(cfg: &FeishuCliConfig, anchor_message_id: &str, text: &str) -> Result<()> {
    let normalized = if text.trim().is_empty() {
        "(No response)"
    } else {
        text
    };
    for chunk in split_markdown_chunks(normalized, CARDKIT_MARKDOWN_MAX_BYTES) {
        let card_json = build_static_markdown_card_json(&chunk).to_string();
        if let Err(err) = reply_in_thread_interactive_raw(cfg, anchor_message_id, &card_json).await
        {
            warn!(
                profile = %cfg.profile,
                error = %err,
                "static Feishu Markdown card reply failed; falling back to plain text reply"
            );
            if let Err(text_err) = reply_in_thread_plain_text(cfg, anchor_message_id, &chunk).await
            {
                warn!(
                    profile = %cfg.profile,
                    error = %text_err,
                    "lark-cli plain text reply failed"
                );
                return Err(text_err);
            }
        }
    }
    Ok(())
}

fn extract_feishu_text(raw_content: &str, mentions: Option<&Vec<serde_json::Value>>) -> String {
    let mut text = if let Ok(v) = serde_json::from_str::<serde_json::Value>(raw_content) {
        v.get("text")
            .and_then(|t| t.as_str())
            .unwrap_or(raw_content)
            .to_string()
    } else {
        raw_content.to_string()
    };

    if let Some(list) = mentions {
        for m in list {
            if let Some(key) = m.get("key").and_then(|v| v.as_str()) {
                text = text.replace(key, " ");
            }
            if let Some(name) = m.get("name").and_then(|v| v.as_str()) {
                text = text.replace(&format!("@{name}"), " ");
            }
        }
    }
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn feishu_text_extractor_strips_mentions() {
        let raw = r#"{"text":"@_user_1 fix tests in AdeckDaemon"}"#;
        let mentions = vec![serde_json::json!({"key": "@_user_1", "name": "AdeckDaemon"})];
        assert_eq!(
            extract_feishu_text(raw, Some(&mentions)),
            "fix tests in AdeckDaemon"
        );
    }

    #[test]
    fn ready_stderr_matcher_only_matches_event_ready_marker() {
        assert!(is_ready_stderr_line("[event] ready event_key=im.message.receive_v1"));
        assert!(!is_ready_stderr_line(
            "[event] listening for events (key=im.message.receive_v1)"
        ));
        assert!(!is_ready_stderr_line(
            r#"{"ok":false,"error":{"type":"validation","message":"another bus already connected"}}"#
        ));
        assert!(!is_ready_stderr_line("[event] disconnected"));
    }

    #[tokio::test]
    async fn build_consume_command_keeps_stdin_open_and_shuts_down_on_eof() {
        let script_path = std::env::temp_dir().join(format!(
            "adeck-feishu-cli-test-{}.sh",
            std::process::id()
        ));
        std::fs::write(&script_path, "#!/bin/sh\ncat >/dev/null\n").expect("write test script");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&script_path, std::fs::Permissions::from_mode(0o755))
                .expect("chmod test script");
        }

        let cfg = FeishuCliConfig {
            cli_path: script_path.to_string_lossy().to_string(),
            profile: "test_profile".to_string(),
            ..FeishuCliConfig::default()
        };
        let mut cmd = build_consume_command(&cfg);
        let args: Vec<_> = cmd
            .as_std()
            .get_args()
            .map(|a| a.to_string_lossy().to_string())
            .collect();
        assert_eq!(
            args,
            vec![
                "event",
                "consume",
                "im.message.receive_v1",
                "--profile",
                "test_profile",
            ]
        );

        let mut child = cmd.spawn().expect("spawn mock lark-cli");
        let child_stdin = child.stdin.take();
        assert!(child_stdin.is_some());

        // Process stays alive while stdin handle is retained.
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(child.try_wait().expect("try_wait").is_none());

        // Closing stdin via shutdown_consumer lets the child exit cleanly with code 0.
        shutdown_consumer(&mut child, child_stdin).await;
        let status = child.try_wait().expect("try_wait after shutdown");
        let _ = std::fs::remove_file(&script_path);
        assert!(status.map(|s| s.success()).unwrap_or(false));
    }

    #[test]
    fn extract_reaction_id_handles_direct_and_wrapped_json() {
        assert_eq!(
            extract_reaction_id(r#"{"reaction_id":"rx_123","reaction_type":{"emoji_type":"OnIt"}}"#),
            Some("rx_123".to_string())
        );
        assert_eq!(
            extract_reaction_id(r#"{"ok":true,"data":{"reaction_id":"rx_456"}}"#),
            Some("rx_456".to_string())
        );
        assert_eq!(
            extract_reaction_id("debug line\n{\"data\":{\"reaction_id\":\"rx_789\"}}\n"),
            Some("rx_789".to_string())
        );
        assert_eq!(extract_reaction_id(""), None);
        assert_eq!(extract_reaction_id(r#"{"reaction_id":"   "}"#), None);
    }

    #[tokio::test]
    async fn add_and_delete_reaction_round_trips_reaction_id() {
        let base = std::env::temp_dir().join(format!(
            "adeck-feishu-reaction-test-{}",
            std::process::id()
        ));
        let script_path = base.with_extension("sh");
        let log_path = base.with_extension("log");
        let script = format!(
            "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"{}\"\nif [ \"$3\" = \"create\" ]; then\n  printf '{{\"reaction_id\":\"rx_onit_1\"}}\\n'\nfi\n",
            log_path.display()
        );
        std::fs::write(&script_path, script).expect("write mock lark-cli");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&script_path, std::fs::Permissions::from_mode(0o755))
                .expect("chmod mock lark-cli");
        }

        let cfg = FeishuCliConfig {
            cli_path: script_path.to_string_lossy().to_string(),
            profile: "test_profile".to_string(),
            ..FeishuCliConfig::default()
        };

        let reaction_id = add_reaction(&cfg, "om_msg_1", "OnIt")
            .await
            .expect("add_reaction");
        assert_eq!(reaction_id.as_deref(), Some("rx_onit_1"));

        delete_reaction(&cfg, "om_msg_1", reaction_id.as_deref().unwrap())
            .await
            .expect("delete_reaction");

        let logged = std::fs::read_to_string(&log_path).expect("read invocation log");
        let _ = std::fs::remove_file(&script_path);
        let _ = std::fs::remove_file(&log_path);

        let lines: Vec<&str> = logged.lines().collect();
        assert_eq!(lines.len(), 2);
        assert!(lines[0].contains("im reactions create --as bot --profile test_profile"));
        assert!(lines[0].contains(r#""emoji_type":"OnIt""#));
        assert!(lines[1].contains("im reactions delete --as bot --profile test_profile"));
        assert!(lines[1].contains(r#""message_id":"om_msg_1""#));
        assert!(lines[1].contains(r#""reaction_id":"rx_onit_1""#));
    }

    #[test]
    fn group_mention_only_requires_explicit_bot_mention() {
        let other_user = vec![serde_json::json!({
            "key": "@_user_1",
            "id": {"open_id": "ou_other_person"},
            "name": "Alice"
        })];
        let broadcast_all = vec![serde_json::json!({
            "key": "@_all",
            "id": {"open_id": "all"},
            "name": "All"
        })];
        let bot_mention = vec![serde_json::json!({
            "key": "@_user_1",
            "id": {"open_id": "ou_bot_self"},
            "name": "AI Avatar"
        })];
        let mixed_mentions = vec![
            serde_json::json!({
                "key": "@_user_1",
                "id": {"open_id": "ou_other_person"},
                "name": "Alice"
            }),
            serde_json::json!({
                "key": "@_user_2",
                "id": {"open_id": "ou_bot_self"},
                "name": "AI Avatar"
            }),
        ];

        // Mentioning another user must never trigger the bot, regardless of whether
        // bot_open_id or bot_name is configured.
        assert!(!is_bot_mentioned(
            Some(&other_user),
            Some("ou_bot_self"),
            Some("AI Avatar")
        ));
        assert!(!is_bot_mentioned(
            Some(&other_user),
            None,
            Some("AI Avatar")
        ));
        assert!(!is_bot_mentioned(Some(&other_user), None, None));

        // @all broadcasts must not trigger the bot.
        assert!(!is_bot_mentioned(
            Some(&broadcast_all),
            Some("ou_bot_self"),
            Some("All")
        ));
        assert!(!is_bot_mentioned(Some(&broadcast_all), None, Some("All")));

        // Empty or missing mentions must not trigger the bot.
        assert!(!is_bot_mentioned(None, Some("ou_bot_self"), Some("AI Avatar")));
        assert!(!is_bot_mentioned(
            Some(&Vec::new()),
            Some("ou_bot_self"),
            Some("AI Avatar")
        ));

        // Explicit bot open_id match triggers both alone and alongside other mentions.
        assert!(is_bot_mentioned(
            Some(&bot_mention),
            Some("ou_bot_self"),
            Some("AI Avatar")
        ));
        assert!(is_bot_mentioned(
            Some(&mixed_mentions),
            Some("ou_bot_self"),
            Some("AI Avatar")
        ));

        // When bot_open_id is known, a different user sharing the bot's display name
        // must still not trigger the bot.
        let imposter = vec![serde_json::json!({
            "key": "@_user_1",
            "id": {"open_id": "ou_imposter"},
            "name": "AI Avatar"
        })];
        assert!(!is_bot_mentioned(
            Some(&imposter),
            Some("ou_bot_self"),
            Some("AI Avatar")
        ));

        // When bot_open_id is unavailable, exact bot_name match works as a bounded
        // fallback while non-matching mentions remain ignored.
        assert!(is_bot_mentioned(
            Some(&bot_mention),
            None,
            Some("AI Avatar")
        ));
    }

    #[test]
    fn parse_bot_identity_supports_lark_cli_and_raw_shapes() {
        let lark_cli_data = r#"{
            "ok": true,
            "identity": "bot",
            "data": {
                "activate_status": 2,
                "app_name": "AI Avatar",
                "open_id": "ou_55034469ee6e05265092b4baa8a4fcb5"
            }
        }"#;
        assert_eq!(
            parse_bot_identity_from_stdout(lark_cli_data),
            Some(BotIdentity {
                open_id: Some("ou_55034469ee6e05265092b4baa8a4fcb5".to_string()),
                app_name: Some("AI Avatar".to_string()),
            })
        );

        let nested_bot = r#"{"data":{"bot":{"open_id":"ou_nested","app_name":"Nested Bot"}}}"#;
        assert_eq!(
            parse_bot_identity_from_stdout(nested_bot),
            Some(BotIdentity {
                open_id: Some("ou_nested".to_string()),
                app_name: Some("Nested Bot".to_string()),
            })
        );

        let top_level_bot = r#"{"bot":{"open_id":"ou_top","app_name":"Top Bot"}}"#;
        assert_eq!(
            parse_bot_identity_from_stdout(top_level_bot),
            Some(BotIdentity {
                open_id: Some("ou_top".to_string()),
                app_name: Some("Top Bot".to_string()),
            })
        );

        assert_eq!(parse_bot_identity_from_stdout(r#"{"ok":true,"data":{}}"#), None);
    }

    #[test]
    fn streaming_card_json_matches_cardkit_v2_schema() {
        let card = build_streaming_card_json("Thinking…");
        assert_eq!(card["schema"], "2.0");
        assert_eq!(card["config"]["streaming_mode"], true);
        assert_eq!(card["config"]["update_multi"], true);
        assert_eq!(card["config"]["width_mode"], "fill");
        assert_eq!(card["config"]["summary"]["content"], CARDKIT_GENERATING_SUMMARY);
        assert_eq!(card["config"]["streaming_config"]["print_strategy"], "fast");
        assert_eq!(card["body"]["elements"][0]["tag"], "collapsible_panel");
        assert_eq!(card["body"]["elements"][0]["element_id"], CARDKIT_STEPS_PANEL_ID);
        assert_eq!(card["body"]["elements"][0]["expanded"], false);
        assert_eq!(
            card["body"]["elements"][0]["elements"][0]["element_id"],
            CARDKIT_STEPS_ELEMENT_ID
        );
        assert_eq!(card["body"]["elements"][1]["tag"], "markdown");
        assert_eq!(card["body"]["elements"][1]["element_id"], CARDKIT_STREAM_ELEMENT_ID);
        assert_eq!(card["body"]["elements"][1]["content"], "Thinking…");

        // Final card with steps includes collapsible_panel (collapsed); without steps omits it.
        let final_with_steps = build_final_card_json(
            Some("**执行过程** · 共 1 步 · 3s"),
            Some("1. ✅ **Bash** `git status`"),
            "All clean.",
        );
        assert_eq!(final_with_steps["config"]["streaming_mode"], false);
        assert_eq!(final_with_steps["body"]["elements"].as_array().unwrap().len(), 2);
        assert_eq!(final_with_steps["body"]["elements"][0]["tag"], "collapsible_panel");
        assert_eq!(final_with_steps["body"]["elements"][0]["expanded"], false);
        assert_eq!(final_with_steps["body"]["elements"][1]["content"], "All clean.");

        let final_without_steps = build_final_card_json(None, None, "Hello!");
        assert_eq!(final_without_steps["body"]["elements"].as_array().unwrap().len(), 1);
        assert_eq!(final_without_steps["body"]["elements"][0]["tag"], "markdown");
        assert_eq!(final_without_steps["body"]["elements"][0]["content"], "Hello!");

        let close_payload = build_close_streaming_settings_payload(
            "## Summary\nAll **tests** passed.",
            7,
            "uuid-7",
        );
        assert_eq!(close_payload["sequence"], 7);
        assert_eq!(close_payload["uuid"], "uuid-7");
        let parsed_settings: serde_json::Value =
            serde_json::from_str(close_payload["settings"].as_str().unwrap())
                .expect("settings must be valid stringified JSON");
        assert_eq!(parsed_settings["config"]["streaming_mode"], false);
        assert_eq!(
            parsed_settings["config"]["summary"]["content"],
            "Summary All **tests** passed."
        );
    }

    #[test]
    fn streaming_card_state_tracks_execution_steps_and_keeps_deltas_append_only() {
        let mut state = StreamingCardState::default();
        assert_eq!(state.render_markdown(), "Thinking…");
        assert!(state.render_steps_markdown().is_none());

        assert!(state.apply_event(&CoordinatorTurnStreamEvent::Activity {
            session_id: "s1".to_string(),
            activity: adeck_daemon_runtime::CoordinatorActivity {
                id: "a1".to_string(),
                name: "Bash".to_string(),
                input: r#"{"command":"cargo test -p adeck-daemon","description":"Run tests"}"#
                    .to_string(),
                output: None,
                status: "running".to_string(),
                ..Default::default()
            },
        }));
        assert_eq!(
            state.render_markdown(),
            "*Running `Bash`: `cargo test -p adeck-daemon`…*"
        );
        let steps_md = state.render_steps_markdown().expect("steps rendered");
        assert!(steps_md.contains("🔄 **Bash** `cargo test -p adeck-daemon`"));

        // Completing the same activity updates it in place with output preview.
        assert!(state.apply_event(&CoordinatorTurnStreamEvent::Activity {
            session_id: "s1".to_string(),
            activity: adeck_daemon_runtime::CoordinatorActivity {
                id: "a1".to_string(),
                name: "Bash".to_string(),
                input: r#"{"command":"cargo test -p adeck-daemon"}"#.to_string(),
                output: Some("test result: ok. 12 passed; 0 failed".to_string()),
                status: "completed".to_string(),
                ..Default::default()
            },
        }));
        let completed_steps = state.render_steps_markdown().expect("completed steps");
        assert!(completed_steps.contains("✅ **Bash** `cargo test -p adeck-daemon`"));
        assert!(completed_steps.contains("test result: ok. 12 passed; 0 failed"));
        assert!(state
            .render_steps_header()
            .unwrap()
            .contains("共 1 步"));

        assert!(state.apply_event(&CoordinatorTurnStreamEvent::Delta {
            session_id: "s1".to_string(),
            delta: "Hello ".to_string(),
            accumulated_len: 6,
        }));
        assert_eq!(state.render_markdown(), "Hello ");

        // Once text deltas have started, status updates must not mutate the
        // Markdown prefix so Feishu CardKit typewriter diffing stays smooth.
        assert!(!state.apply_event(&CoordinatorTurnStreamEvent::Status {
            session_id: "s1".to_string(),
            status: "Finishing".to_string(),
        }));
        assert_eq!(state.render_markdown(), "Hello ");

        assert!(state.apply_event(&CoordinatorTurnStreamEvent::Delta {
            session_id: "s1".to_string(),
            delta: "**Feishu**".to_string(),
            accumulated_len: 16,
        }));
        assert_eq!(state.render_markdown(), "Hello **Feishu**");

        assert!(state.apply_event(&CoordinatorTurnStreamEvent::Reset {
            session_id: "s1".to_string(),
        }));
        assert_eq!(
            state.render_markdown(),
            "*Completed `Bash`: `cargo test -p adeck-daemon`*"
        );
    }

    #[test]
    fn feishu_card_renders_cursor_tool_call_and_thinking_steps_from_agent_core() {
        let reg = adeck_daemon_core::CliAdapterRegistry::load_embedded().unwrap();
        let driver = reg.driver("cursor").unwrap();
        let mut decoder = driver.create_stream_decoder();
        let mut state = StreamingCardState::default();

        let lines = [
            r#"{"type":"system","subtype":"init","session_id":"cur-feishu-1","model":"sonnet-4"}"#,
            r#"{"type":"thinking","subtype":"delta","text":"Checking workspace files"}"#,
            r#"{"type":"thinking","subtype":"completed"}"#,
            r#"{"type":"tool_call","subtype":"started","call_id":"call_1","tool_call":{"shellToolCall":{"args":{"command":"git status -sb"}}}}"#,
            r###"{"type":"tool_call","subtype":"completed","call_id":"call_1","tool_call":{"shellToolCall":{"args":{"command":"git status -sb"},"result":{"success":{"exitCode":0,"interleavedOutput":"## main\n"}}}}}"###,
            r#"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Repo is clean."}]}}"#,
        ];

        for line in lines {
            for ev in decoder.push_line(line) {
                match ev {
                    adeck_agent_core::CanonicalEvent::Delta { text } => {
                        state.apply_event(&CoordinatorTurnStreamEvent::Delta {
                            session_id: "s1".to_string(),
                            delta: text,
                            accumulated_len: decoder.accumulated_len(),
                        });
                    }
                    adeck_agent_core::CanonicalEvent::Status { status } => {
                        state.apply_event(&CoordinatorTurnStreamEvent::Status {
                            session_id: "s1".to_string(),
                            status,
                        });
                    }
                    adeck_agent_core::CanonicalEvent::Activity { activity } => {
                        state.apply_event(&CoordinatorTurnStreamEvent::Activity {
                            session_id: "s1".to_string(),
                            activity: adeck_daemon_runtime::CoordinatorActivity::from(activity),
                        });
                    }
                    _ => {}
                }
            }
        }

        let steps_md = state
            .render_steps_markdown()
            .expect("Feishu steps panel must be populated for Cursor tool_call + thinking");
        assert!(steps_md.contains("Thinking"));
        assert!(steps_md.contains("Checking workspace files"));
        assert!(steps_md.contains("Bash"));
        assert!(steps_md.contains("git status -sb"));
        assert!(steps_md.contains("## main"));
        assert_eq!(state.render_markdown(), "Repo is clean.");
    }

    #[test]
    fn split_markdown_chunks_respects_utf8_boundaries() {
        let text = "第一段内容\n\n第二段内容也很长\n第三段收尾";
        let chunks = split_markdown_chunks(text, 24);
        assert!(chunks.len() >= 2);
        for chunk in &chunks {
            assert!(chunk.len() <= 24);
        }
        assert_eq!(chunks.join("\n").replace("\n\n", "\n"), "第一段内容\n第二段内容也很长\n第三段收尾");
    }

    #[tokio::test]
    async fn streaming_card_session_executes_full_cardkit_lifecycle() {
        let base = std::env::temp_dir().join(format!(
            "adeck-feishu-cardkit-stream-{}-{}",
            std::process::id(),
            Uuid::new_v4()
        ));
        let script_path = base.with_extension("sh");
        let log_path = base.with_extension("log");
        let script = format!(
            r#"#!/bin/sh
body=$(cat)
printf '%s|||%s\n' "$*" "$body" >> "{}"
if [ "$1" = "api" ] && [ "$2" = "POST" ] && [ "$3" = "/open-apis/cardkit/v1/cards" ]; then
  printf '{{"ok":true,"data":{{"card_id":"card_stream_42"}}}}\n'
  exit 0
fi
printf '{{"ok":true,"data":{{}}}}\n'
"#,
            log_path.display()
        );
        std::fs::write(&script_path, script).expect("write mock lark-cli");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&script_path, std::fs::Permissions::from_mode(0o755))
                .expect("chmod mock lark-cli");
        }

        let cfg = FeishuCliConfig {
            cli_path: script_path.to_string_lossy().to_string(),
            profile: "stream_profile".to_string(),
            ..FeishuCliConfig::default()
        };

        let session = FeishuStreamingCardSession::start_with_interval(
            &cfg,
            "om_anchor_99",
            Duration::from_millis(10),
        )
        .await
        .expect("start streaming session");

        let mut on_stream = session.event_callback();
        on_stream(CoordinatorTurnStreamEvent::Activity {
            session_id: "sess_1".to_string(),
            activity: adeck_daemon_runtime::CoordinatorActivity {
                id: "act_1".to_string(),
                name: "Bash".to_string(),
                input: r#"{"command":"git status -sb"}"#.to_string(),
                output: Some("## main".to_string()),
                status: "completed".to_string(),
                ..Default::default()
            },
        });
        tokio::time::sleep(Duration::from_millis(60)).await;
        on_stream(CoordinatorTurnStreamEvent::Delta {
            session_id: "sess_1".to_string(),
            delta: "Step 1: ".to_string(),
            accumulated_len: 8,
        });
        tokio::time::sleep(Duration::from_millis(80)).await;
        on_stream(CoordinatorTurnStreamEvent::Delta {
            session_id: "sess_1".to_string(),
            delta: "Streaming **Markdown**".to_string(),
            accumulated_len: 30,
        });
        tokio::time::sleep(Duration::from_millis(80)).await;

        session
            .finish("om_anchor_99", "Step 1: Streaming **Markdown** — Done!")
            .await
            .expect("finish streaming session");

        let logged = std::fs::read_to_string(&log_path).expect("read mock log");
        let _ = std::fs::remove_file(&script_path);
        let _ = std::fs::remove_file(&log_path);

        let calls: Vec<(&str, serde_json::Value)> = logged
            .lines()
            .map(|line| {
                let (args, body) = line.split_once("|||").expect("log delimiter");
                let json: serde_json::Value =
                    serde_json::from_str(body).expect("stdin payload must be JSON");
                (args, json)
            })
            .collect();

        // Expected sequence:
        // 1. POST /open-apis/cardkit/v1/cards (create streaming card entity)
        // 2. im +messages-reply --msg-type interactive --content - (attach card_id to thread)
        // 3..N-2. PUT /open-apis/cardkit/v1/cards/card_stream_42/elements/(md_steps|md_stream)/content
        // N-1. PATCH /open-apis/cardkit/v1/cards/card_stream_42/settings (streaming_mode = false)
        // N. PUT /open-apis/cardkit/v1/cards/card_stream_42 (final card with collapsed steps panel)
        assert!(calls.len() >= 6, "expected at least 6 calls, got {}", calls.len());

        assert!(calls[0]
            .0
            .contains("api POST /open-apis/cardkit/v1/cards --as bot --profile stream_profile --data -"));
        assert_eq!(calls[0].1["type"], "card_json");
        let created_card: serde_json::Value =
            serde_json::from_str(calls[0].1["data"].as_str().unwrap()).unwrap();
        assert_eq!(created_card["schema"], "2.0");
        assert_eq!(created_card["config"]["streaming_mode"], true);
        assert_eq!(created_card["body"]["elements"][0]["tag"], "collapsible_panel");

        assert!(calls[1]
            .0
            .contains("im +messages-reply --as bot --profile stream_profile --message-id om_anchor_99 --reply-in-thread --msg-type interactive --content -"));
        assert_eq!(calls[1].1["type"], "card");
        assert_eq!(calls[1].1["data"]["card_id"], "card_stream_42");

        let mut prev_seq = 0i64;
        let mut saw_steps_update = false;
        let mut saw_stream_update = false;
        for (args, payload) in &calls[2..calls.len() - 2] {
            let is_steps = args.contains(
                "api PUT /open-apis/cardkit/v1/cards/card_stream_42/elements/md_steps/content",
            );
            let is_stream = args.contains(
                "api PUT /open-apis/cardkit/v1/cards/card_stream_42/elements/md_stream/content",
            );
            assert!(is_steps || is_stream, "unexpected intermediate call: {args}");
            if is_steps {
                saw_steps_update = true;
                assert!(payload["content"].as_str().unwrap().contains("git status -sb"));
            }
            if is_stream {
                saw_stream_update = true;
            }
            let seq = payload["sequence"].as_i64().expect("sequence integer");
            assert!(seq > prev_seq, "sequence must strictly increase: {seq} <= {prev_seq}");
            prev_seq = seq;
            assert!(!payload["uuid"].as_str().unwrap_or("").is_empty());
        }
        assert!(saw_steps_update, "expected at least one md_steps streaming update");
        assert!(saw_stream_update, "expected at least one md_stream streaming update");

        let (patch_args, patch_payload) = &calls[calls.len() - 2];
        assert!(patch_args
            .contains("api PATCH /open-apis/cardkit/v1/cards/card_stream_42/settings"));
        let patch_seq = patch_payload["sequence"].as_i64().expect("patch sequence");
        assert_eq!(patch_seq, prev_seq + 1);
        let closed_settings: serde_json::Value =
            serde_json::from_str(patch_payload["settings"].as_str().unwrap()).unwrap();
        assert_eq!(closed_settings["config"]["streaming_mode"], false);
        assert_eq!(
            closed_settings["config"]["summary"]["content"],
            "Step 1: Streaming **Markdown** — Done!"
        );

        let (final_args, final_payload) = calls.last().unwrap();
        assert!(final_args
            .contains("api PUT /open-apis/cardkit/v1/cards/card_stream_42 --as bot"));
        assert_eq!(final_payload["sequence"].as_i64().unwrap(), patch_seq + 1);
        let final_card: serde_json::Value =
            serde_json::from_str(final_payload["card"]["data"].as_str().unwrap()).unwrap();
        assert_eq!(final_card["body"]["elements"][0]["tag"], "collapsible_panel");
        assert_eq!(final_card["body"]["elements"][0]["expanded"], false);
        assert!(final_card["body"]["elements"][0]["header"]["title"]["content"]
            .as_str()
            .unwrap()
            .contains("共 1 步"));
        assert!(final_card["body"]["elements"][0]["elements"][0]["content"]
            .as_str()
            .unwrap()
            .contains("git status -sb"));
        assert_eq!(
            final_card["body"]["elements"][1]["content"],
            "Step 1: Streaming **Markdown** — Done!"
        );
    }

    #[tokio::test]
    async fn cardkit_permission_error_surfaces_for_graceful_fallback_and_static_reply_works() {
        let base = std::env::temp_dir().join(format!(
            "adeck-feishu-cardkit-fallback-{}-{}",
            std::process::id(),
            Uuid::new_v4()
        ));
        let script_path = base.with_extension("sh");
        let log_path = base.with_extension("log");
        let script = format!(
            r#"#!/bin/sh
body=$(cat)
printf '%s|||%s\n' "$*" "$body" >> "{}"
if [ "$1" = "api" ] && [ "$2" = "POST" ] && [ "$3" = "/open-apis/cardkit/v1/cards" ]; then
  printf '{{"code":99991672,"msg":"Access denied: missing cardkit:card:write"}}\n'
  exit 0
fi
printf '{{"ok":true,"data":{{}}}}\n'
"#,
            log_path.display()
        );
        std::fs::write(&script_path, script).expect("write mock lark-cli");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&script_path, std::fs::Permissions::from_mode(0o755))
                .expect("chmod mock lark-cli");
        }

        let cfg = FeishuCliConfig {
            cli_path: script_path.to_string_lossy().to_string(),
            profile: "fallback_profile".to_string(),
            ..FeishuCliConfig::default()
        };

        let start_err = FeishuStreamingCardSession::start(&cfg, "om_anchor_fallback")
            .await
            .err()
            .expect("missing cardkit scope must return error");
        assert!(start_err.to_string().contains("99991672"));

        reply_in_thread(&cfg, "om_anchor_fallback", "**Fallback** Markdown reply")
            .await
            .expect("static Markdown card fallback should succeed");

        let logged = std::fs::read_to_string(&log_path).expect("read fallback log");
        let _ = std::fs::remove_file(&script_path);
        let _ = std::fs::remove_file(&log_path);

        let lines: Vec<&str> = logged.lines().collect();
        assert_eq!(lines.len(), 2);
        let (reply_args, reply_body) = lines[1].split_once("|||").unwrap();
        assert!(reply_args.contains("--msg-type interactive --content -"));
        let card: serde_json::Value = serde_json::from_str(reply_body).unwrap();
        assert_eq!(card["schema"], "2.0");
        assert_eq!(card["body"]["elements"][0]["tag"], "markdown");
        assert_eq!(
            card["body"]["elements"][0]["content"],
            "**Fallback** Markdown reply"
        );
    }

    #[tokio::test]
    async fn streaming_card_recovers_after_feishu_streaming_timeout_300309() {
        let base = std::env::temp_dir().join(format!(
            "adeck-feishu-cardkit-timeout-recovery-{}-{}",
            std::process::id(),
            Uuid::new_v4()
        ));
        let script_path = base.with_extension("sh");
        let log_path = base.with_extension("log");
        let script = format!(
            r#"#!/bin/sh
body=$(cat)
printf '%s|||%s\n' "$*" "$body" >> "{}"
if [ "$1" = "api" ] && [ "$2" = "POST" ] && [ "$3" = "/open-apis/cardkit/v1/cards" ]; then
  printf '{{"ok":true,"data":{{"card_id":"card_timeout_77"}}}}\n'
  exit 0
fi
if [ "$1" = "api" ] && [ "$2" = "PUT" ] && echo "$3" | grep -q "/elements/"; then
  printf '{{"ok":false,"error":{{"code":200850,"message":"ErrMsg: card streaming timeout; "}}}}\n'
  exit 1
fi
printf '{{"ok":true,"data":{{}}}}\n'
"#,
            log_path.display()
        );
        std::fs::write(&script_path, script).expect("write mock lark-cli");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&script_path, std::fs::Permissions::from_mode(0o755))
                .expect("chmod mock lark-cli");
        }

        let cfg = FeishuCliConfig {
            cli_path: script_path.to_string_lossy().to_string(),
            profile: "timeout_profile".to_string(),
            ..FeishuCliConfig::default()
        };

        let session = FeishuStreamingCardSession::start_with_interval(
            &cfg,
            "om_anchor_timeout",
            Duration::from_millis(10),
        )
        .await
        .expect("start streaming session");

        let mut on_stream = session.event_callback();
        on_stream(CoordinatorTurnStreamEvent::Activity {
            session_id: "sess_timeout".to_string(),
            activity: adeck_daemon_runtime::CoordinatorActivity {
                id: "act_t1".to_string(),
                name: "Read".to_string(),
                input: r#"{"file_path":"/tmp/report.md"}"#.to_string(),
                output: Some("# Report".to_string()),
                status: "completed".to_string(),
                ..Default::default()
            },
        });
        tokio::time::sleep(Duration::from_millis(80)).await;

        session
            .finish("om_anchor_timeout", "Final answer delivered after 10m+")
            .await
            .expect("finish must still deliver final card via full PUT");

        let logged = std::fs::read_to_string(&log_path).expect("read log");
        let _ = std::fs::remove_file(&script_path);
        let _ = std::fs::remove_file(&log_path);

        let lines: Vec<&str> = logged.lines().collect();
        // Should stop hammering streaming element updates after 200850, skip PATCH /settings,
        // and finalize directly with PUT /open-apis/cardkit/v1/cards/card_timeout_77.
        assert!(lines
            .last()
            .unwrap()
            .contains("api PUT /open-apis/cardkit/v1/cards/card_timeout_77"));
        assert!(!lines.iter().any(|l| l.contains("/settings")));
        let (_, final_body) = lines.last().unwrap().split_once("|||").unwrap();
        let final_req: serde_json::Value = serde_json::from_str(final_body).unwrap();
        let final_card: serde_json::Value =
            serde_json::from_str(final_req["card"]["data"].as_str().unwrap()).unwrap();
        assert_eq!(final_card["body"]["elements"][0]["tag"], "collapsible_panel");
        assert!(final_card["body"]["elements"][0]["elements"][0]["content"]
            .as_str()
            .unwrap()
            .contains("/tmp/report.md"));
        assert_eq!(
            final_card["body"]["elements"][1]["content"],
            "Final answer delivered after 10m+"
        );
    }
}
