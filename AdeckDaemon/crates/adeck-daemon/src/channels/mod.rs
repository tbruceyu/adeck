pub mod feishu_cli;
pub mod wechat_claw;

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use anyhow::Result;
use adeck_daemon_core::{AttentionState, Channel, ChannelKind, StateStore};
use adeck_daemon_runtime::{
    CoordinatorTurnRequest, CoordinatorTurnStreamEvent, EventBus, ExecutionBroker, HookWorkerServer,
};
use tokio::sync::watch;
use tracing::{info, warn};

/// Normalized inbound message from any messaging channel (WeChat Claw, Feishu CLI, etc.).
#[derive(Debug, Clone)]
pub struct InboundEnvelope {
    pub channel_id: String,
    pub channel_kind: ChannelKind,
    pub agent_id: Option<String>,
    pub route_key: String,
    pub route_aliases: Vec<String>,
    pub reply_target: serde_json::Value,
    pub sender_id: String,
    pub text: String,
    pub default_target_id: Option<String>,
    pub default_executor: Option<String>,
}

/// Parsed slash command shared across WeChat Claw and Feishu CLI bots.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BotCommand {
    Help,
    Status,
    Targets,
    NewSession(Option<String>),
    ListSessions,
    SwitchSession(usize),
    ResolveAttention(String),
    ConfirmLatest,
    CancelLatest,
    Continue,
    Prompt(String),
}

impl BotCommand {
    pub fn parse(raw: &str) -> Self {
        let trimmed = raw.trim();
        if !trimmed.starts_with('/') {
            return Self::Prompt(trimmed.to_string());
        }
        let mut parts = trimmed.splitn(2, char::is_whitespace);
        let cmd = parts.next().unwrap_or("").to_ascii_lowercase();
        let rest = parts.next().map(str::trim).unwrap_or("");
        match cmd.as_str() {
            "/help" => Self::Help,
            "/status" => Self::Status,
            "/targets" => Self::Targets,
            "/new" => Self::NewSession(if rest.is_empty() {
                None
            } else {
                Some(rest.to_string())
            }),
            "/sessions" => Self::ListSessions,
            "/switch" | "/session" => rest
                .parse::<usize>()
                .ok()
                .filter(|n| *n > 0)
                .map(Self::SwitchSession)
                .unwrap_or(Self::Help),
            "/resolve" | "/answer" if !rest.is_empty() => Self::ResolveAttention(rest.to_string()),
            "/confirm" | "/approve" | "/allow" => Self::ConfirmLatest,
            "/cancel" | "/stop" | "/deny" => Self::CancelLatest,
            "/continue" | "/resume" => Self::Continue,
            _ => Self::Prompt(trimmed.to_string()),
        }
    }
}

/// Manages lifecycle of all independent Bot channel adapters (WeChat Claw & Feishu CLI)
/// and routes inbound messages to isolated AdeckDaemon sessions.
pub struct ChannelRuntime {
    pub store: Arc<StateStore>,
    pub events: EventBus,
    pub ingress: Arc<HookWorkerServer>,
    pub broker: Arc<ExecutionBroker>,
    pub adeck_daemon_bin: String,
    pub bridge_control_socket: String,
    pub bridge_base_url: Option<String>,
    stop_signals: Mutex<HashMap<String, watch::Sender<bool>>>,
}

impl ChannelRuntime {
    pub fn new(
        store: Arc<StateStore>,
        events: EventBus,
        ingress: Arc<HookWorkerServer>,
        broker: Arc<ExecutionBroker>,
        adeck_daemon_bin: String,
        bridge_control_socket: String,
        bridge_base_url: Option<String>,
    ) -> Arc<Self> {
        Arc::new(Self {
            store,
            events,
            ingress,
            broker,
            adeck_daemon_bin,
            bridge_control_socket,
            bridge_base_url,
            stop_signals: Mutex::new(HashMap::new()),
        })
    }

    pub fn start_all_enabled(self: &Arc<Self>) {
        let channels = match self.store.list_channels() {
            Ok(list) => list,
            Err(e) => {
                warn!(error = %e, "failed to load configured channels");
                return;
            }
        };
        for ch in channels {
            if ch.enabled {
                self.start_channel(ch);
            }
        }
    }

    pub fn start_channel(self: &Arc<Self>, channel: Channel) {
        self.stop_channel(&channel.id);
        let (stop_tx, stop_rx) = watch::channel(false);
        self.stop_signals
            .lock()
            .unwrap()
            .insert(channel.id.clone(), stop_tx);

        let rt = Arc::clone(self);
        match channel.kind {
            ChannelKind::WechatClaw => {
                info!(channel = %channel.name, "starting WeChat Claw adapter");
                tokio::spawn(async move {
                    wechat_claw::run_loop(rt, channel, stop_rx).await;
                });
            }
            ChannelKind::FeishuCli => {
                info!(channel = %channel.name, "starting Feishu CLI adapter");
                tokio::spawn(async move {
                    feishu_cli::run_loop(rt, channel, stop_rx).await;
                });
            }
            _ => {}
        }
    }

    pub fn stop_channel(&self, channel_id: &str) {
        if let Some(tx) = self.stop_signals.lock().unwrap().remove(channel_id) {
            let _ = tx.send(true);
        }
    }

    pub fn stop_all(&self) {
        let mut map = self.stop_signals.lock().unwrap();
        for (_, tx) in map.drain() {
            let _ = tx.send(true);
        }
    }

    /// Proactively send a message through any configured Bot channel
    /// (Feishu CLI, WeChat Claw, or Webhook).
    pub async fn send_bot_message(
        &self,
        channel_id_or_name: &str,
        target_id: Option<&str>,
        target_type: Option<&str>,
        text: &str,
    ) -> Result<serde_json::Value> {
        let ch = self
            .store
            .get_channel(channel_id_or_name)?
            .ok_or_else(|| anyhow::anyhow!("channel '{channel_id_or_name}' not found"))?;
        let caps = ch.kind.capabilities();
        if !caps.proactive_push {
            anyhow::bail!(
                "channel '{}' ({}) does not support proactive notifications: {}",
                ch.name,
                ch.kind.as_str(),
                caps.unsupported_delivery_reason(ch.kind)
            );
        }
        match ch.kind {
            ChannelKind::FeishuCli => {
                let tid = target_id
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| ch.config.get("default_chat_id").and_then(|v| v.as_str()))
                    .ok_or_else(|| anyhow::anyhow!("target_id is required for Feishu send"))?;
                let ttype = target_type.unwrap_or("group");
                feishu_cli::send_message(&ch, tid, ttype, text).await?;
                Ok(serde_json::json!({"ok": true, "channel": ch.name, "target_id": tid}))
            }
            ChannelKind::Webhook => {
                let url = target_id
                    .filter(|s| s.starts_with("http://") || s.starts_with("https://"))
                    .or_else(|| ch.config.get("url").and_then(|v| v.as_str()))
                    .ok_or_else(|| anyhow::anyhow!("webhook URL not configured on channel"))?;
                let client = reqwest::Client::builder()
                    .timeout(std::time::Duration::from_secs(15))
                    .build()?;
                let resp = client
                    .post(url)
                    .json(&serde_json::json!({
                        "msg_type": "text",
                        "content": { "text": text },
                        "text": text,
                    }))
                    .send()
                    .await?;
                if !resp.status().is_success() {
                    anyhow::bail!("webhook returned HTTP {}", resp.status());
                }
                Ok(serde_json::json!({"ok": true, "channel": ch.name, "url": url}))
            }
            _ => anyhow::bail!("channel kind {:?} does not support proactive bot send", ch.kind),
        }
    }

    /// Background subscriber that proactively pushes `attention.opened`, terminal
    /// `dispatch.finished`/`project.advanced`, and `cron.deliver` events to Bot channels.
    pub fn start_outbound_notifier(self: &Arc<Self>) {
        let rt = Arc::clone(self);
        let mut rx = self.events.subscribe();
        tokio::spawn(async move {
            loop {
                let ev = match rx.recv().await {
                    Ok(e) => e,
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                };

                if ev.event_type == "cron.deliver" {
                    if let (Some(ch_id), Some(text)) = (
                        ev.payload["channel_id"].as_str(),
                        ev.payload["text"].as_str(),
                    ) {
                        if let Ok(Some(ch)) = rt.store.get_channel(ch_id)
                            && !ch.kind.capabilities().cron_delivery
                        {
                            warn!(
                                channel_id = %ch.id,
                                channel_kind = %ch.kind.as_str(),
                                reason = %ch.kind.capabilities().unsupported_delivery_reason(ch.kind),
                                "skipping Cron delivery for channel without cron_delivery capability"
                            );
                            continue;
                        }
                        let tid = ev.payload["target_id"].as_str();
                        let ttype = ev.payload["target_type"].as_str();
                        if let Err(e) = rt.send_bot_message(ch_id, tid, ttype, text).await {
                            warn!(channel_id = %ch_id, error = %e, "failed to deliver Cron output to channel");
                        }
                    }
                    continue;
                }

                let Some(ref sid) = ev.session_id else {
                    continue;
                };
                let Ok(Some(session)) = rt.store.get_session(sid) else {
                    continue;
                };
                let Some(ref channel_id) = session.channel_id else {
                    continue;
                };
                let Ok(Some(channel)) = rt.store.get_channel(channel_id) else {
                    continue;
                };
                if !channel.enabled {
                    continue;
                }

                let outbound_text = match ev.event_type.as_str() {
                    "attention.opened" => {
                        let aid = ev.payload["id"].as_str().unwrap_or("");
                        let short_id = &aid[..aid.len().min(8)];
                        let title = ev.payload["title"].as_str().unwrap_or("Attention required");
                        let detail = ev.payload["detail"].as_str().unwrap_or("");
                        Some(format!(
                            "[AdeckDaemon Approval Needed `{short_id}`]\n{title}\n{detail}\n\nReply `/confirm` to allow, `/cancel` to deny, or `/resolve <answer>`."
                        ))
                    }
                    "dispatch.finished" => {
                        let did = ev.payload["dispatch_id"].as_str().unwrap_or("");
                        let short_id = &did[..did.len().min(8)];
                        let state = ev.payload["state"]
                            .as_str()
                            .or_else(|| ev.payload["outcome"].as_str())
                            .unwrap_or("finished");
                        let summary = ev.payload["summary"].as_str().unwrap_or("");
                        if summary.is_empty() {
                            None
                        } else {
                            Some(format!(
                                "[AdeckDaemon Dispatch `{short_id}` {state}]\n{summary}"
                            ))
                        }
                    }
                    "turn.interrupted_by_restart" => {
                        let preview = ev.payload["prompt_preview"].as_str().unwrap_or("").trim();
                        if preview.is_empty() {
                            Some(
                                "[AdeckDaemon] Previous task was interrupted by a service restart.\n\nReply `/continue` to resume where it left off."
                                    .to_string(),
                            )
                        } else {
                            Some(format!(
                                "[AdeckDaemon] Previous task was interrupted by a service restart (\"{preview}\").\n\nReply `/continue` to resume where it left off."
                            ))
                        }
                    }
                    "project.advanced" => {
                        let pstate = ev.payload["project_state"].as_str().unwrap_or("");
                        if matches!(pstate, "succeeded" | "failed" | "blocked") {
                            let pid = ev.payload["project_id"].as_str().unwrap_or("");
                            let short_id = &pid[..pid.len().min(8)];
                            Some(format!(
                                "[AdeckDaemon Orchestration `{short_id}`] Project reached state: {pstate}"
                            ))
                        } else {
                            None
                        }
                    }
                    _ => None,
                };

                let Some(text) = outbound_text else {
                    continue;
                };

                match channel.kind {
                    ChannelKind::WechatClaw => {
                        if let Some(to_user) = session.reply_target["to_user_id"].as_str() {
                            let ctx_tok = session.reply_target["context_token"].as_str();
                            if let Err(e) =
                                wechat_claw::push_notification(&channel, to_user, ctx_tok, &text)
                                    .await
                            {
                                warn!(channel = %channel.name, error = %e, "failed to push WeChat Claw notification");
                            }
                        }
                    }
                    ChannelKind::FeishuCli => {
                        if let Some(anchor) = session.reply_target["root_id"]
                            .as_str()
                            .or_else(|| session.reply_target["message_id"].as_str())
                        {
                            if let Err(e) =
                                feishu_cli::push_notification(&channel, anchor, &text).await
                            {
                                warn!(channel = %channel.name, error = %e, "failed to push Feishu notification");
                            }
                        }
                    }
                    _ => {}
                }
            }
        });
    }

    /// Unified inbound message processor shared by WeChat Claw, Feishu CLI, and
    /// any future bot adapter. Enforces automatic session isolation per `route_key`.
    pub async fn handle_inbound(self: &Arc<Self>, env: InboundEnvelope) -> Result<String> {
        self.handle_inbound_streaming(env, |_| {}).await
    }

    /// Unified inbound message processor with live Coordinator streaming callbacks.
    /// Non-prompt slash commands return immediately without invoking `on_stream`.
    pub async fn handle_inbound_streaming<F>(
        self: &Arc<Self>,
        env: InboundEnvelope,
        on_stream: F,
    ) -> Result<String>
    where
        F: FnMut(CoordinatorTurnStreamEvent) + Send + 'static,
    {
        let _ = self.events.emit(
            "channel.inbound",
            None,
            None,
            None,
            serde_json::json!({
                "channel_id": env.channel_id,
                "channel_kind": env.channel_kind,
                "route_key": env.route_key,
                "sender_id": env.sender_id,
            }),
        );
        let cmd = BotCommand::parse(&env.text);
        match cmd {
            BotCommand::Help => Ok(help_text().to_string()),
            BotCommand::Targets => {
                let targets = self.store.list_targets()?;
                let lines: Vec<String> = targets
                    .iter()
                    .map(|t| {
                        format!(
                            "- {} ({:?}) status={:?} clis=[{}]",
                            t.name,
                            t.kind,
                            t.status,
                            t.capabilities.installed_clis.join(", ")
                        )
                    })
                    .collect();
                Ok(format!("Targets:\n{}", lines.join("\n")))
            }
            BotCommand::ListSessions => {
                let sessions = self
                    .store
                    .list_sessions(Some(&env.channel_id), 15)?;
                if sessions.is_empty() {
                    return Ok("No sessions yet. Send a message or `/new` to start one.".into());
                }
                let lines: Vec<String> = sessions
                    .iter()
                    .enumerate()
                    .map(|(idx, s)| {
                        let title = if s.title.is_empty() {
                            &s.session_key
                        } else {
                            &s.title
                        };
                        format!("{}. [{}] {}", idx + 1, &s.id[..8], title)
                    })
                    .collect();
                Ok(format!("Isolated Sessions:\n{}", lines.join("\n")))
            }
            BotCommand::Status => {
                let dispatches = self.store.list_dispatches(None, true, 20)?;
                let attentions = self.store.list_attentions(true)?;
                let mut out = format!(
                    "Active dispatches: {}\nOpen approvals/questions: {}",
                    dispatches.len(),
                    attentions.len()
                );
                for d in dispatches.iter().take(5) {
                    out.push_str(&format!(
                        "\n- [{}] {}/{} state={:?} note={}",
                        &d.id[..8],
                        d.target_id,
                        d.executor,
                        d.state,
                        d.progress_note.as_deref().unwrap_or("-")
                    ));
                }
                for a in attentions.iter().take(5) {
                    out.push_str(&format!(
                        "\n! [{}] {} — {}",
                        &a.id[..8],
                        a.title,
                        a.detail
                    ));
                }
                Ok(out)
            }
            BotCommand::ConfirmLatest => {
                let open = self.open_attentions_for_channel(&env.channel_id, env.agent_id.as_deref())?;
                let Some(att) = open.first() else {
                    return Ok("No pending approval or question.".into());
                };
                self.ingress.resolve_attention(
                    &att.id,
                    AttentionState::Resolved,
                    serde_json::json!({"decision": "allow", "answer": "allow"}),
                )?;
                Ok(format!("Approved `{}` ({}).", att.title, &att.id[..8]))
            }
            BotCommand::CancelLatest => {
                let mut stopped_parts: Vec<String> = Vec::new();
                // 1. Stop any active coordinator turn / dispatches / attentions for this channel's session(s).
                let active_turns = self.broker.list_coordinator_turns(None, true, 20);
                let matching_session_id = active_turns
                    .iter()
                    .find(|t| {
                        t.session_key == env.route_key
                            || t.channel_id.as_deref() == Some(env.channel_id.as_str())
                            || (env.agent_id.is_some() && t.agent_id == env.agent_id)
                    })
                    .map(|t| t.session_id.clone());

                if let Some(sid) = matching_session_id {
                    let report = crate::state::stop_session_execution(
                        &self.store,
                        &self.broker,
                        &self.ingress,
                        &sid,
                    )
                    .await;
                    if report.stopped_turn {
                        stopped_parts.push(format!("stopped active turn in `{}`", &sid[..sid.len().min(8)]));
                    }
                    if report.stopped_dispatches > 0 {
                        stopped_parts.push(format!("stopped {} dispatch(es)", report.stopped_dispatches));
                    }
                    if report.dismissed_attentions > 0 {
                        stopped_parts.push(format!("denied {} approval(s)", report.dismissed_attentions));
                    }
                }

                if !stopped_parts.is_empty() {
                    return Ok(format!("Canceled: {}.", stopped_parts.join(", ")));
                }

                // 2. Fallback: deny latest open approval or stop latest active dispatch.
                let open = self.open_attentions_for_channel(&env.channel_id, env.agent_id.as_deref())?;
                if let Some(att) = open.first() {
                    self.ingress.resolve_attention(
                        &att.id,
                        AttentionState::Dismissed,
                        serde_json::json!({"decision": "deny", "answer": "deny"}),
                    )?;
                    return Ok(format!("Denied `{}` ({}).", att.title, &att.id[..8]));
                }
                let active = self.store.list_dispatches(None, true, 5)?;
                if let Some(disp) = active.first() {
                    self.broker.stop(&disp.id).await?;
                    return Ok(format!("Stopped active dispatch `{}`.", &disp.id[..8]));
                }
                Ok("Nothing pending or running to cancel.".into())
            }
            BotCommand::ResolveAttention(answer) => {
                let open = self.open_attentions_for_channel(&env.channel_id, env.agent_id.as_deref())?;
                let Some(att) = open.first() else {
                    return Ok("No pending question or approval to answer.".into());
                };
                self.ingress.resolve_attention(
                    &att.id,
                    AttentionState::Resolved,
                    serde_json::json!({"decision": "allow", "answer": answer}),
                )?;
                Ok(format!("Resolved `{}` with your answer.", &att.id[..8]))
            }
            BotCommand::NewSession(title) => {
                let (mut session, _) = self.store.resolve_or_create_session(
                    &env.route_key,
                    &env.route_aliases,
                    Some(&env.channel_id),
                    env.channel_kind,
                    &env.reply_target,
                    title.as_deref(),
                    env.default_target_id.as_deref(),
                    None,
                    env.default_executor.as_deref(),
                )?;
                if let Some(ref aid) = env.agent_id
                    && !aid.trim().is_empty()
                    && session.agent_id.as_deref() != Some(aid.trim())
                {
                    let _ = self.store.set_session_agent(&session.id, Some(aid.trim()));
                    session.agent_id = Some(aid.trim().to_string());
                }
                let _ = self.store.ensure_session_workspace(
                    self.broker.config(),
                    &mut session,
                    None,
                    env.agent_id.as_deref(),
                );
                Ok(format!(
                    "Started new isolated session `{}` (home digest: {}).",
                    &session.id[..8],
                    session.runtime_home_digest
                ))
            }
            BotCommand::SwitchSession(index) => {
                let sessions = self.store.list_sessions(Some(&env.channel_id), 20)?;
                if let Some(target_sess) = sessions.get(index - 1) {
                    Ok(format!(
                        "Switched to session `{}` ({}).",
                        &target_sess.id[..8],
                        target_sess.title
                    ))
                } else {
                    Ok(format!("Session index {index} out of range."))
                }
            }
            BotCommand::Continue | BotCommand::Prompt(_) => {
                let prompt = match cmd {
                    BotCommand::Continue => {
                        adeck_daemon_runtime::INTERRUPTED_TURN_CONTINUE_PROMPT.to_string()
                    }
                    BotCommand::Prompt(text) => text,
                    _ => unreachable!(),
                };
                let (mut session, _created) = self.store.resolve_or_create_session(
                    &env.route_key,
                    &env.route_aliases,
                    Some(&env.channel_id),
                    env.channel_kind,
                    &env.reply_target,
                    None,
                    env.default_target_id.as_deref(),
                    None,
                    env.default_executor.as_deref(),
                )?;
                if let Some(ref aid) = env.agent_id
                    && !aid.trim().is_empty()
                    && session.agent_id.as_deref() != Some(aid.trim())
                {
                    let _ = self.store.set_session_agent(&session.id, Some(aid.trim()));
                    session.agent_id = Some(aid.trim().to_string());
                }

                let _ = self.store.ensure_session_workspace(
                    self.broker.config(),
                    &mut session,
                    None,
                    env.agent_id.as_deref(),
                );

                self.store.append_message(
                    &session.id,
                    None,
                    "user",
                    &prompt,
                    &serde_json::json!({
                        "channel_id": env.channel_id,
                        "sender_id": env.sender_id,
                    }),
                )?;

                // Leave model, reasoning_effort, and permission_mode unset so
                // ExecutionBroker resolves bound Bot overrides ahead of global
                // runtime defaults rather than letting global defaults shadow Bot settings.
                let turn = self
                    .broker
                    .run_coordinator_turn_streaming(
                        CoordinatorTurnRequest {
                            session_id: session.id.clone(),
                            prompt,
                            agent_id: env.agent_id.clone().or(session.agent_id.clone()),
                            coordinator_cli: env.default_executor.clone(),
                            model: None,
                            reasoning_effort: None,
                            permission_mode: None,
                            workspace_path: session.default_workspace.clone(),
                            bridge_control_socket: self.bridge_control_socket.clone(),
                            bridge_base_url: self.bridge_base_url.clone(),
                            adeck_daemon_bin: self.adeck_daemon_bin.clone(),
                        },
                        on_stream,
                    )
                    .await;

                let reply = match turn {
                    Ok(res) => {
                        let mut assistant_meta = serde_json::json!({
                            "coordinator_cli": res.coordinator_cli,
                            "exit_code": res.exit_code,
                        });
                        if !res.activities.is_empty() {
                            assistant_meta["activities"] = serde_json::json!(&res.activities);
                        }
                        if let Some(ref usage) = res.usage {
                            assistant_meta["usage"] = serde_json::json!(usage);
                        }
                        let _ = self.store.append_message(
                            &session.id,
                            None,
                            "assistant",
                            &res.reply,
                            &assistant_meta,
                        );
                        res.reply
                    }
                    Err(e) if adeck_daemon_runtime::is_coordinator_turn_canceled(&e) => {
                        "Task stopped by user.".to_string()
                    }
                    Err(e) => format!("AdeckDaemon Coordinator error: {e}"),
                };
                Ok(reply)
            }
        }
    }

    fn open_attentions_for_channel(
        &self,
        channel_id: &str,
        agent_id: Option<&str>,
    ) -> Result<Vec<adeck_daemon_core::Attention>> {
        select_open_attentions_for_channel(&self.store, channel_id, agent_id)
    }
}

/// Prefer open attentions belonging to sessions owned by this channel or its
/// bound Bot before falling back to global open attentions so multiple Bots
/// do not resolve each other's approvals accidentally.
fn select_open_attentions_for_channel(
    store: &StateStore,
    channel_id: &str,
    agent_id: Option<&str>,
) -> Result<Vec<adeck_daemon_core::Attention>> {
    let all_open = store.list_attentions(true)?;
    if all_open.is_empty() {
        return Ok(all_open);
    }
    let mut channel_scoped = Vec::new();
    let mut bot_scoped = Vec::new();
    for att in &all_open {
        let Some(ref sid) = att.session_id else {
            continue;
        };
        if let Ok(Some(session)) = store.get_session(sid) {
            if session.channel_id.as_deref() == Some(channel_id) {
                channel_scoped.push(att.clone());
            } else if let Some(aid) = agent_id
                && session.agent_id.as_deref() == Some(aid)
            {
                bot_scoped.push(att.clone());
            }
        }
    }
    if !channel_scoped.is_empty() {
        return Ok(channel_scoped);
    }
    if !bot_scoped.is_empty() {
        return Ok(bot_scoped);
    }
    Ok(all_open)
}

fn help_text() -> &'static str {
    "AdeckDaemon Commands:\n\
     - Send any message to talk to AdeckDaemon Coordinator in this isolated session\n\
     - /new [title] — start a fresh isolated session\n\
     - /sessions — list recent isolated sessions\n\
     - /switch <N> — switch active session\n\
     - /status — inspect running dispatches and open approvals\n\
     - /targets — list local and SSH execution targets\n\
     - /confirm — approve latest pending permission request\n\
     - /resolve <answer> — answer latest worker question\n\
     - /continue — resume a task interrupted by a service restart\n\
     - /cancel — deny latest approval or stop latest active dispatch"
}

#[cfg(test)]
mod tests {
    use super::*;
    use adeck_daemon_core::AttentionKind;

    #[test]
    fn bot_command_parser_handles_slash_commands() {
        assert_eq!(BotCommand::parse("/status"), BotCommand::Status);
        assert_eq!(BotCommand::parse("/new Build API"), BotCommand::NewSession(Some("Build API".into())));
        assert_eq!(BotCommand::parse("/switch 2"), BotCommand::SwitchSession(2));
        assert_eq!(BotCommand::parse("/resolve use postgres"), BotCommand::ResolveAttention("use postgres".into()));
        assert_eq!(BotCommand::parse("/continue"), BotCommand::Continue);
        assert_eq!(BotCommand::parse("/resume"), BotCommand::Continue);
        assert_eq!(BotCommand::parse("deploy backend"), BotCommand::Prompt("deploy backend".into()));
    }

    #[test]
    fn open_attentions_prefer_channel_then_bot_then_global() {
        let store = StateStore::open_in_memory().unwrap();
        let (sess_a, _) = store
            .resolve_or_create_session(
                "feishu:bot-a:chat-1",
                &[],
                Some("ch-feishu-a"),
                ChannelKind::FeishuCli,
                &serde_json::json!({}),
                Some("Bot A Feishu"),
                None,
                None,
                None,
            )
            .unwrap();
        store.set_session_agent(&sess_a.id, Some("coder")).unwrap();

        let (sess_b, _) = store
            .resolve_or_create_session(
                "wechat:bot-b:user-1",
                &[],
                Some("ch-wechat-b"),
                ChannelKind::WechatClaw,
                &serde_json::json!({}),
                Some("Bot B WeChat"),
                None,
                None,
                None,
            )
            .unwrap();
        store.set_session_agent(&sess_b.id, Some("devops")).unwrap();

        let att_a = store
            .create_attention(
                Some(&sess_a.id),
                None,
                "local",
                AttentionKind::PermissionRequest,
                "Coder approval",
                "Run cargo test",
                &[],
                &serde_json::json!({}),
            )
            .unwrap();
        let att_b = store
            .create_attention(
                Some(&sess_b.id),
                None,
                "local",
                AttentionKind::PermissionRequest,
                "DevOps approval",
                "Restart nginx",
                &[],
                &serde_json::json!({}),
            )
            .unwrap();

        // Channel A sees only Channel A's attention first.
        let scoped_a =
            select_open_attentions_for_channel(&store, "ch-feishu-a", Some("coder")).unwrap();
        assert_eq!(scoped_a.len(), 1);
        assert_eq!(scoped_a[0].id, att_a.id);

        // Channel B sees only Channel B's attention first.
        let scoped_b =
            select_open_attentions_for_channel(&store, "ch-wechat-b", Some("devops")).unwrap();
        assert_eq!(scoped_b.len(), 1);
        assert_eq!(scoped_b[0].id, att_b.id);

        // Another channel bound to the same Bot ("coder") falls back to Bot scope before global.
        let same_bot =
            select_open_attentions_for_channel(&store, "ch-other", Some("coder")).unwrap();
        assert_eq!(same_bot.len(), 1);
        assert_eq!(same_bot[0].id, att_a.id);
    }
}
