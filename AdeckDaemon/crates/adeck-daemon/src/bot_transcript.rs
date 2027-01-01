//! Canonical Bot session transcript enrichment inside `adeck-daemon`.
//!
//! Resolves a Bot session's backing local CLI transcript (`coordinator_cli_session_id`)
//! through `adeck-agent-core` and merges canonical `thinking`, `tools` (with full
//! arguments, `has_output`, `timestamp_secs`, and `checklist_meta`), `diffs`, and
//! interleaved `responses` onto the Bot session's wire messages so macOS, iOS, and
//! Web render Bot turns identically to ordinary Visual Agent sessions — without any
//! upper-layer transcript parsing.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use adeck_agent_core::checklist;
use adeck_agent_core::diffs::CodeDiffRecord;
use adeck_agent_core::ir::THINKING_ACTIVITY_NAME;
use adeck_agent_core::prompt_helpers::{is_internal_user_text, strip_prompt_wrappers};
use adeck_agent_core::tools::ToolUseRecord;
use adeck_agent_core::transcript_paths::{
    canonical_transcript_provider, locate_underlying_cli_transcript,
};
use adeck_daemon_core::{Message, Session, StateStore};
use serde_json::{Value, json};

use crate::agent_api::{AgentCoreService, TranscriptSnapshot};
use crate::state::AppContext;

const MAX_TOOL_INPUT_CHARS: usize = 2_000;
const MAX_THINKING_CHARS: usize = 4_000;
const MAX_TOOL_OUTPUT_CHARS: usize = 3_000;
const MAX_DIFF_PATCH_CHARS: usize = 12_000;
const MAX_TOOLS_PER_TURN: usize = 120;
const MAX_DIFFS_PER_TURN: usize = 60;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct BotTranscriptResolution {
    pub agent_id: String,
    pub transcript_path: String,
}

#[derive(Debug, Clone)]
pub(crate) struct BotEnrichmentOutput {
    pub resolution: Option<BotTranscriptResolution>,
    pub messages: Vec<Message>,
    pub live_transcript_turn: Option<Value>,
}

#[derive(Debug, Clone)]
struct TranscriptResponseSegment {
    text: String,
    timestamp_secs: Option<f64>,
}

#[derive(Debug, Clone)]
struct TranscriptTurn {
    turn_id: Option<String>,
    prompt_text: Option<String>,
    prompt_ts: Option<f64>,
    responses: Vec<TranscriptResponseSegment>,
    tools: Vec<ToolUseRecord>,
    diffs: Vec<CodeDiffRecord>,
}

impl TranscriptTurn {
    fn started_at(&self) -> Option<f64> {
        self.prompt_ts
            .or_else(|| self.tools.iter().filter_map(|t| t.timestamp_secs).next())
            .or_else(|| self.responses.iter().filter_map(|r| r.timestamp_secs).next())
    }

    fn ended_at(&self) -> Option<f64> {
        let mut max_ts: Option<f64> = None;
        for ts in self
            .prompt_ts
            .into_iter()
            .chain(self.tools.iter().filter_map(|t| t.timestamp_secs))
            .chain(self.diffs.iter().filter_map(|d| d.timestamp_secs))
            .chain(self.responses.iter().filter_map(|r| r.timestamp_secs))
        {
            if ts.is_finite() {
                max_ts = Some(max_ts.map_or(ts, |prev| prev.max(ts)));
            }
        }
        max_ts
    }
}

#[derive(Debug)]
struct BotTurnSpan {
    last_assistant_idx: Option<usize>,
    user_text: Option<String>,
    user_ts_secs: Option<f64>,
    coordinator_cli: Option<String>,
}

/// Resolves the canonical `(agent_id, transcript_path)` for a Bot session if its
/// `coordinator_cli_session_id` maps to a local CLI transcript on disk.
pub(crate) fn resolve_bot_session_transcript(
    store: &StateStore,
    data_dir: &Path,
    session: &Session,
    messages: &[Message],
) -> Option<BotTranscriptResolution> {
    let cli_sid = session
        .coordinator_cli_session_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())?;

    let mut candidate_agents: Vec<String> = Vec::new();
    let mut push_candidate = |raw: Option<&str>| {
        let Some(raw) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
            return;
        };
        let canonical = canonical_transcript_provider(raw);
        if !canonical.is_empty() && !candidate_agents.contains(&canonical) {
            candidate_agents.push(canonical);
        }
    };

    // 1. Most recent assistant message's explicit `coordinator_cli` takes priority
    //    because a Bot session may have changed engines since creation.
    for msg in messages.iter().rev() {
        if msg.role.eq_ignore_ascii_case("assistant")
            && let Some(cli) = msg
                .metadata
                .get("coordinator_cli")
                .and_then(Value::as_str)
        {
            push_candidate(Some(cli));
            break;
        }
    }

    // 2. Session-level executor override.
    push_candidate(session.default_executor.as_deref());

    // 3. Bound Bot's configured default executor.
    if let Some(agent_id) = session.agent_id.as_deref()
        && let Ok(Some(bot)) = store.get_agent(agent_id)
    {
        push_candidate(bot.default_executor.as_deref());
    }

    // 4. Global runtime default coordinator CLI.
    if let Ok(defaults) = store.load_runtime_defaults() {
        push_candidate(defaults.default_coordinator_cli.as_deref());
    }

    let workspace = session
        .default_workspace
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let home_dir = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/"));

    for agent in candidate_agents {
        if let Some(found) = locate_underlying_cli_transcript(
            &agent, cli_sid, workspace, data_dir, &home_dir,
        ) {
            return Some(BotTranscriptResolution {
                agent_id: agent,
                transcript_path: found,
            });
        }
    }
    None
}

/// Enriches a Bot session's messages (and optional in-flight live turn) using
/// `adeck-daemon`'s cached `AgentCoreService` transcript parser so Bot output
/// matches ordinary Visual Agent sessions 1:1.
pub(crate) async fn enrich_bot_session(
    ctx: &AppContext,
    session: &Session,
    messages: Vec<Message>,
    is_running: bool,
) -> BotEnrichmentOutput {
    enrich_bot_session_with_parts(
        &ctx.store,
        &ctx.agent_core,
        &ctx.config.data_dir,
        session,
        messages,
        is_running,
    )
    .await
}

pub(crate) async fn enrich_bot_session_with_parts(
    store: &StateStore,
    agent_core: &AgentCoreService,
    data_dir: &Path,
    session: &Session,
    messages: Vec<Message>,
    is_running: bool,
) -> BotEnrichmentOutput {
    let mut enriched_messages = messages;
    let message_count = enriched_messages.len();
    for (idx, msg) in enriched_messages.iter_mut().enumerate() {
        let force_terminal = !is_running || idx + 1 < message_count;
        backfill_existing_activities_metadata(&mut msg.metadata, force_terminal);
    }

    let resolution = resolve_bot_session_transcript(store, data_dir, session, &enriched_messages);
    let Some(ref resolved) = resolution else {
        return BotEnrichmentOutput {
            resolution: None,
            messages: enriched_messages,
            live_transcript_turn: None,
        };
    };

    let Ok(snapshot) = agent_core
        .snapshot_session_transcript(&resolved.agent_id, &resolved.transcript_path)
        .await
    else {
        return BotEnrichmentOutput {
            resolution,
            messages: enriched_messages,
            live_transcript_turn: None,
        };
    };

    let live_turn = apply_transcript_snapshot_to_bot_messages(
        &mut enriched_messages,
        &resolved.agent_id,
        &snapshot,
        is_running,
    );

    BotEnrichmentOutput {
        resolution,
        messages: enriched_messages,
        live_transcript_turn: live_turn,
    }
}

/// Ensures even non-transcript Bot activities carry canonical `checklist_meta`,
/// `has_output` flags computed by `adeck-agent-core`, and terminal statuses on
/// completed turns.
fn backfill_existing_activities_metadata(metadata: &mut Value, force_terminal_status: bool) {
    let Some(acts) = metadata
        .as_object_mut()
        .and_then(|obj| obj.get_mut("activities"))
        .and_then(Value::as_array_mut)
    else {
        return;
    };

    for act in acts.iter_mut() {
        let Some(obj) = act.as_object_mut() else {
            continue;
        };
        if force_terminal_status
            && obj
                .get("status")
                .and_then(Value::as_str)
                .is_some_and(|s| s.eq_ignore_ascii_case("running"))
        {
            obj.insert("status".to_string(), Value::String("completed".to_string()));
        }
        let name = obj
            .get("name")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        let input = obj
            .get("input")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        if obj.get("has_output").is_none() {
            let has_out = obj
                .get("output")
                .and_then(Value::as_str)
                .is_some_and(|s| !s.is_empty());
            obj.insert("has_output".to_string(), Value::Bool(has_out));
        }
        if obj.get("checklist_meta").is_none()
            && let Some(meta) = checklist::summarize_checklist_tool(&name, &input)
            && let Ok(val) = serde_json::to_value(meta)
        {
            obj.insert("checklist_meta".to_string(), val);
        }
    }
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    let mut iter = text.chars();
    let prefix: String = iter.by_ref().take(max_chars).collect();
    if iter.next().is_some() {
        format!("{prefix}…")
    } else {
        prefix
    }
}

fn normalize_prompt_for_match(raw: &str) -> String {
    let stripped = strip_prompt_wrappers(raw);
    stripped
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn group_transcript_turns(snapshot: &TranscriptSnapshot) -> Vec<TranscriptTurn> {
    let mut turns: Vec<TranscriptTurn> = Vec::new();
    let mut turn_idx_by_id: HashMap<String, usize> = HashMap::new();

    for msg in &snapshot.messages {
        let is_user = msg.role.eq_ignore_ascii_case("user");
        if is_user {
            let cleaned = strip_prompt_wrappers(&msg.text);
            if cleaned.is_empty() || is_internal_user_text(&cleaned) {
                continue;
            }
            let idx = turns.len();
            if let Some(ref tid) = msg.turn_id {
                turn_idx_by_id.entry(tid.clone()).or_insert(idx);
            }
            turns.push(TranscriptTurn {
                turn_id: msg.turn_id.clone(),
                prompt_text: Some(cleaned),
                prompt_ts: msg.timestamp_secs,
                responses: Vec::new(),
                tools: Vec::new(),
                diffs: Vec::new(),
            });
        } else if msg.role.eq_ignore_ascii_case("assistant") {
            let trimmed = msg.text.trim();
            if trimmed.is_empty() {
                continue;
            }
            let target_idx = msg
                .turn_id
                .as_ref()
                .and_then(|tid| turn_idx_by_id.get(tid).copied())
                .or_else(|| turns.len().checked_sub(1));
            let idx = match target_idx {
                Some(i) => i,
                None => {
                    let i = turns.len();
                    if let Some(ref tid) = msg.turn_id {
                        turn_idx_by_id.insert(tid.clone(), i);
                    }
                    turns.push(TranscriptTurn {
                        turn_id: msg.turn_id.clone(),
                        prompt_text: None,
                        prompt_ts: msg.timestamp_secs,
                        responses: Vec::new(),
                        tools: Vec::new(),
                        diffs: Vec::new(),
                    });
                    i
                }
            };
            turns[idx].responses.push(TranscriptResponseSegment {
                text: trimmed.to_string(),
                timestamp_secs: msg.timestamp_secs,
            });
        }
    }

    if turns.is_empty() && (!snapshot.tools.is_empty() || !snapshot.diffs.is_empty()) {
        turns.push(TranscriptTurn {
            turn_id: snapshot.tools.first().and_then(|t| t.turn_id.clone()),
            prompt_text: None,
            prompt_ts: snapshot.tools.first().and_then(|t| t.timestamp_secs),
            responses: Vec::new(),
            tools: Vec::new(),
            diffs: Vec::new(),
        });
    }

    let turn_count = turns.len();
    let turn_starts: Vec<Option<f64>> = turns.iter().map(|t| t.prompt_ts).collect();
    let resolve_turn_idx = |turn_id: Option<&str>, ts: Option<f64>| -> Option<usize> {
        if let Some(tid) = turn_id
            && let Some(&idx) = turn_idx_by_id.get(tid)
        {
            return Some(idx);
        }
        if let Some(ts) = ts {
            let mut matched: Option<usize> = None;
            for (i, start) in turn_starts.iter().enumerate() {
                if let Some(s) = start
                    && ts + 1.0 >= *s
                {
                    matched = Some(i);
                }
            }
            if matched.is_some() {
                return matched;
            }
        }
        turn_count.checked_sub(1)
    };

    for tool in &snapshot.tools {
        if let Some(idx) = resolve_turn_idx(tool.turn_id.as_deref(), tool.timestamp_secs) {
            turns[idx].tools.push(tool.clone());
        }
    }
    for diff in &snapshot.diffs {
        if let Some(idx) = resolve_turn_idx(diff.turn_id.as_deref(), diff.timestamp_secs) {
            turns[idx].diffs.push(diff.clone());
        }
    }

    turns
}

fn collect_bot_turn_spans(messages: &[Message]) -> Vec<BotTurnSpan> {
    let mut spans: Vec<BotTurnSpan> = Vec::new();
    for (idx, msg) in messages.iter().enumerate() {
        if msg.role.eq_ignore_ascii_case("user") {
            let ts = msg.created_at.timestamp_millis() as f64 / 1000.0;
            spans.push(BotTurnSpan {
                last_assistant_idx: None,
                user_text: Some(msg.content.clone()),
                user_ts_secs: Some(ts),
                coordinator_cli: None,
            });
        } else {
            if spans.is_empty() {
                spans.push(BotTurnSpan {
                    last_assistant_idx: None,
                    user_text: None,
                    user_ts_secs: None,
                    coordinator_cli: None,
                });
            }
            if let Some(last) = spans.last_mut() {
                if msg.role.eq_ignore_ascii_case("assistant") {
                    last.last_assistant_idx = Some(idx);
                    if let Some(cli) = msg
                        .metadata
                        .get("coordinator_cli")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        last.coordinator_cli = Some(cli.to_string());
                    }
                }
            }
        }
    }
    spans
}

fn matches_bot_turn_to_transcript(bot: &BotTurnSpan, tr: &TranscriptTurn) -> u8 {
    let Some(bot_raw) = bot.user_text.as_deref() else {
        return 0;
    };
    let bot_norm = normalize_prompt_for_match(bot_raw);
    let tr_norm = tr
        .prompt_text
        .as_deref()
        .map(normalize_prompt_for_match)
        .unwrap_or_default();

    let ts_delta_ok = match (bot.user_ts_secs, tr.started_at()) {
        (Some(b), Some(t)) => {
            let delta = t - b;
            (-15.0..=300.0).contains(&delta)
        }
        _ => true,
    };

    // Score 3: exact normalized prompt equality within reasonable window.
    if !bot_norm.is_empty() && !tr_norm.is_empty() && bot_norm == tr_norm && ts_delta_ok {
        return 3;
    }

    // Score 2: coordinator prompt wrapper contains the user's message (typically turn 0
    // where AdeckDaemon prepends its coordinator system instructions before the prompt).
    if !bot_norm.is_empty()
        && !tr_norm.is_empty()
        && tr_norm.contains(&bot_norm)
        && ts_delta_ok
    {
        return 2;
    }

    // Score 1: tight timestamp alignment when text was rewritten (e.g. image placeholders).
    if let (Some(b), Some(t)) = (bot.user_ts_secs, tr.started_at()) {
        let delta = t - b;
        if (-5.0..=45.0).contains(&delta) {
            return 1;
        }
    }

    0
}

fn serialize_wire_tool(tool: &ToolUseRecord, force_terminal_status: bool) -> Value {
    let is_thinking = tool.name == THINKING_ACTIVITY_NAME;
    let input_limit = if is_thinking {
        MAX_THINKING_CHARS
    } else {
        MAX_TOOL_INPUT_CHARS
    };
    let input = truncate_chars(&tool.input, input_limit);
    let has_output = tool.output.as_ref().is_some_and(|s| !s.is_empty());
    let output = tool
        .output
        .as_deref()
        .filter(|s| !s.is_empty())
        .map(|s| truncate_chars(s, MAX_TOOL_OUTPUT_CHARS));
    let checklist_meta = checklist::summarize_checklist_tool(&tool.name, &tool.input);
    let status = if force_terminal_status && tool.status.eq_ignore_ascii_case("running") {
        "completed"
    } else {
        tool.status.as_str()
    };

    let mut obj = serde_json::Map::new();
    obj.insert("id".to_string(), json!(tool.id));
    obj.insert("name".to_string(), json!(tool.name));
    obj.insert("input".to_string(), json!(input));
    if let Some(out) = output {
        obj.insert("output".to_string(), json!(out));
    }
    obj.insert("has_output".to_string(), json!(has_output));
    obj.insert("status".to_string(), json!(status));
    if let Some(ts) = tool.timestamp_secs {
        obj.insert("timestamp_secs".to_string(), json!(ts));
    }
    if let Some(meta) = checklist_meta
        && let Ok(val) = serde_json::to_value(meta)
    {
        obj.insert("checklist_meta".to_string(), val);
    }
    Value::Object(obj)
}

fn serialize_wire_diff(diff: &CodeDiffRecord) -> Value {
    let patch = truncate_chars(&diff.patch, MAX_DIFF_PATCH_CHARS);
    let mut obj = serde_json::Map::new();
    obj.insert("id".to_string(), json!(diff.id));
    obj.insert("tool_name".to_string(), json!(diff.tool_name));
    obj.insert("file_path".to_string(), json!(diff.file_path));
    obj.insert("patch".to_string(), json!(patch));
    obj.insert("additions".to_string(), json!(diff.additions));
    obj.insert("deletions".to_string(), json!(diff.deletions));
    if let Some(ref tid) = diff.turn_id {
        obj.insert("turn_id".to_string(), json!(tid));
    }
    if let Some(ts) = diff.timestamp_secs {
        obj.insert("timestamp_secs".to_string(), json!(ts));
    }
    Value::Object(obj)
}

fn serialize_wire_responses(responses: &[TranscriptResponseSegment]) -> Vec<Value> {
    responses
        .iter()
        .map(|seg| {
            let mut obj = serde_json::Map::new();
            obj.insert("text".to_string(), json!(seg.text));
            if let Some(ts) = seg.timestamp_secs {
                obj.insert("timestamp_secs".to_string(), json!(ts));
            }
            Value::Object(obj)
        })
        .collect()
}

/// Applies parsed transcript turns onto Bot SQLite messages in-place and returns
/// an optional `live_transcript_turn` payload for an in-flight trailing turn.
pub(crate) fn apply_transcript_snapshot_to_bot_messages(
    messages: &mut [Message],
    transcript_agent_id: &str,
    snapshot: &TranscriptSnapshot,
    is_running: bool,
) -> Option<Value> {
    let tr_turns = group_transcript_turns(snapshot);
    if tr_turns.is_empty() {
        return None;
    }

    let bot_spans = collect_bot_turn_spans(messages);
    if bot_spans.is_empty() {
        return None;
    }

    let mut next_tr_cursor = 0usize;
    let mut live_transcript_turn: Option<Value> = None;
    let last_span_idx = bot_spans.len().saturating_sub(1);

    for (span_idx, span) in bot_spans.iter().enumerate() {
        // Respect multi-engine Bot sessions: if this completed turn explicitly ran on
        // a different CLI provider than the active transcript, leave it untouched.
        if let Some(ref turn_cli) = span.coordinator_cli {
            let turn_provider = canonical_transcript_provider(turn_cli);
            if !turn_provider.is_empty() && turn_provider != transcript_agent_id {
                continue;
            }
        }

        // Find the earliest best-matching transcript turn at or after `next_tr_cursor`.
        let mut best: Option<(usize, u8)> = None;
        for (tr_idx, tr) in tr_turns.iter().enumerate().skip(next_tr_cursor) {
            let score = matches_bot_turn_to_transcript(span, tr);
            if score == 0 {
                continue;
            }
            if best.is_none_or(|(_, best_score)| score > best_score) {
                best = Some((tr_idx, score));
                if score == 3 {
                    break;
                }
            }
        }

        let Some((matched_tr_idx, _)) = best else {
            continue;
        };
        next_tr_cursor = matched_tr_idx + 1;
        let tr = &tr_turns[matched_tr_idx];

        let wire_tools: Vec<Value> = tr
            .tools
            .iter()
            .take(MAX_TOOLS_PER_TURN)
            .map(|t| serialize_wire_tool(t, span.last_assistant_idx.is_some()))
            .collect();
        let wire_diffs: Vec<Value> = tr
            .diffs
            .iter()
            .take(MAX_DIFFS_PER_TURN)
            .map(serialize_wire_diff)
            .collect();

        if let Some(a_idx) = span.last_assistant_idx {
            let meta = &mut messages[a_idx].metadata;
            if !meta.is_object() {
                *meta = json!({});
            }
            if let Some(obj) = meta.as_object_mut() {
                if !wire_tools.is_empty() {
                    obj.insert("activities".to_string(), Value::Array(wire_tools));
                }
                if !wire_diffs.is_empty() {
                    obj.insert("diffs".to_string(), Value::Array(wire_diffs));
                }
                if tr.responses.len() > 1 {
                    obj.insert(
                        "responses".to_string(),
                        Value::Array(serialize_wire_responses(&tr.responses)),
                    );
                }
                if let Some(started) = tr.started_at() {
                    obj.insert("turn_started_at_secs".to_string(), json!(started));
                }
                if let Some(ended) = tr.ended_at() {
                    obj.insert("turn_ended_at_secs".to_string(), json!(ended));
                }
            }
        } else if is_running && span_idx == last_span_idx {
            let mut payload = serde_json::Map::new();
            if let Some(ref tid) = tr.turn_id {
                payload.insert("turn_id".to_string(), json!(tid));
            }
            if let Some(started) = tr.started_at() {
                payload.insert("started_at_secs".to_string(), json!(started));
            }
            payload.insert("activities".to_string(), Value::Array(wire_tools));
            payload.insert("diffs".to_string(), Value::Array(wire_diffs));
            if !tr.responses.is_empty() {
                payload.insert(
                    "responses".to_string(),
                    Value::Array(serialize_wire_responses(&tr.responses)),
                );
            }
            if let Some(ref checklist) = snapshot.checklist
                && let Ok(val) = serde_json::to_value(checklist)
            {
                payload.insert("checklist".to_string(), val);
            }
            live_transcript_turn = Some(Value::Object(payload));
        }
    }

    live_transcript_turn
}

#[cfg(test)]
mod tests {
    use super::*;
    use adeck_agent_core::ir::TranscriptMessage;
    use chrono::TimeZone;

    fn make_msg(
        id: &str,
        role: &str,
        content: &str,
        epoch_secs: i64,
        metadata: Value,
    ) -> Message {
        Message {
            id: id.to_string(),
            session_id: "sess-1".to_string(),
            turn_id: None,
            role: role.to_string(),
            content: content.to_string(),
            metadata,
            created_at: chrono::Utc.timestamp_opt(epoch_secs, 0).unwrap(),
        }
    }

    #[test]
    fn enriches_legacy_empty_input_bot_turns_with_thinking_tools_diffs_and_checklist_meta() {
        let mut messages = vec![
            // Turn 0 ran earlier on Claude (must remain untouched when active transcript is agy).
            make_msg("u0", "user", "Run daily check", 1_700_000_000, json!({"source": "cron"})),
            make_msg(
                "a0",
                "assistant",
                "Daily check complete",
                1_700_000_030,
                json!({
                    "coordinator_cli": "claude",
                    "activities": [{"id": "c1", "name": "Bash", "input": "{\"command\":\"ls\"}", "status": "completed"}]
                }),
            ),
            // Turn 1 ran on Antigravity under older daemon (empty input, missing thinking/diffs).
            make_msg("u1", "user", "Fix WeChat channel capability", 1_700_001_000, json!({"source": "api"})),
            make_msg(
                "a1",
                "assistant",
                "Done updating channel capabilities.",
                1_700_001_045,
                json!({
                    "coordinator_cli": "antigravity",
                    "activities": [
                        {"id": "agy-step-2", "name": "read_file", "input": "", "status": "completed"}
                    ]
                }),
            ),
            // Turn 2 is currently running (trailing user message, no assistant message yet).
            make_msg("u2", "user", "Now run tests", 1_700_002_000, json!({"source": "api"})),
        ];

        let snapshot = TranscriptSnapshot {
            messages: vec![
                TranscriptMessage {
                    id: "t-u1".into(),
                    role: "user".into(),
                    text: "You are AdeckDaemon Coordinator...\n\nFix WeChat channel capability".into(),
                    turn_id: Some("agy-step-0".into()),
                    timestamp_secs: Some(1_700_001_003.0),
                    attachments: Vec::new(),
                },
                TranscriptMessage {
                    id: "t-a1".into(),
                    role: "assistant".into(),
                    text: "Done updating channel capabilities.".into(),
                    turn_id: Some("agy-step-0".into()),
                    timestamp_secs: Some(1_700_001_044.0),
                    attachments: Vec::new(),
                },
                TranscriptMessage {
                    id: "t-u2".into(),
                    role: "user".into(),
                    text: "Now run tests".into(),
                    turn_id: Some("agy-step-10".into()),
                    timestamp_secs: Some(1_700_002_002.0),
                    attachments: Vec::new(),
                },
            ],
            tools: vec![
                ToolUseRecord {
                    id: "agy-thinking-1".into(),
                    name: THINKING_ACTIVITY_NAME.into(),
                    input: "Inspecting channel capability matrix".into(),
                    output: None,
                    status: "completed".into(),
                    turn_id: Some("agy-step-0".into()),
                    timestamp_secs: Some(1_700_001_005.0),
                },
                ToolUseRecord {
                    id: "agy-tool-1-0".into(),
                    name: "read_file".into(),
                    input: r#"{"Path":"/repo/src/channels.rs"}"#.into(),
                    output: Some("pub struct ChannelCapability {}".into()),
                    status: "completed".into(),
                    turn_id: Some("agy-step-0".into()),
                    timestamp_secs: Some(1_700_001_006.0),
                },
                ToolUseRecord {
                    id: "agy-tool-2-0".into(),
                    name: "update_steps".into(),
                    input: r#"{"steps":[{"title":"Update capability","status":"done"},{"title":"Run tests","status":"in_progress"}]}"#.into(),
                    output: Some("OK".into()),
                    status: "completed".into(),
                    turn_id: Some("agy-step-0".into()),
                    timestamp_secs: Some(1_700_001_020.0),
                },
                ToolUseRecord {
                    id: "agy-thinking-11".into(),
                    name: THINKING_ACTIVITY_NAME.into(),
                    input: "Running cargo test now".into(),
                    output: None,
                    status: "completed".into(),
                    turn_id: Some("agy-step-10".into()),
                    timestamp_secs: Some(1_700_002_004.0),
                },
                ToolUseRecord {
                    id: "agy-tool-11-0".into(),
                    name: "run_command".into(),
                    input: r#"{"CommandLine":"cargo test"}"#.into(),
                    output: None,
                    status: "running".into(),
                    turn_id: Some("agy-step-10".into()),
                    timestamp_secs: Some(1_700_002_005.0),
                },
            ],
            diffs: vec![CodeDiffRecord {
                id: "diff-1".into(),
                tool_name: "edit_file".into(),
                file_path: "/repo/src/channels.rs".into(),
                patch: "--- a/src/channels.rs\n+++ b/src/channels.rs\n@@ -1 +1 @@\n-old\n+new\n".into(),
                additions: 1,
                deletions: 1,
                turn_id: Some("agy-step-0".into()),
                timestamp_secs: Some(1_700_001_030.0),
            }],
            checklist: None,
        };

        let live = apply_transcript_snapshot_to_bot_messages(
            &mut messages,
            "agy",
            &snapshot,
            true,
        );

        // Turn 0 (Claude) must be preserved intact.
        assert_eq!(messages[1].metadata["activities"][0]["name"], "Bash");

        // Turn 1 (Antigravity) must now contain thinking + decoded read_file + update_steps checklist_meta + diffs.
        let acts1 = messages[3].metadata["activities"].as_array().unwrap();
        assert_eq!(acts1.len(), 3);
        assert_eq!(acts1[0]["name"], THINKING_ACTIVITY_NAME);
        assert_eq!(acts1[1]["name"], "read_file");
        assert!(acts1[1]["input"].as_str().unwrap().contains("/repo/src/channels.rs"));
        assert_eq!(acts1[1]["has_output"], true);
        assert_eq!(acts1[2]["name"], "update_steps");
        assert_eq!(acts1[2]["checklist_meta"]["completed"], 1);
        assert_eq!(acts1[2]["checklist_meta"]["total"], 2);

        let diffs1 = messages[3].metadata["diffs"].as_array().unwrap();
        assert_eq!(diffs1.len(), 1);
        assert_eq!(diffs1[0]["file_path"], "/repo/src/channels.rs");

        // Turn 2 (in-flight) must populate `live_transcript_turn` with thinking + running command.
        let live = live.expect("expected live_transcript_turn for active trailing turn");
        let live_acts = live["activities"].as_array().unwrap();
        assert_eq!(live_acts.len(), 2);
        assert_eq!(live_acts[0]["name"], THINKING_ACTIVITY_NAME);
        assert_eq!(live_acts[1]["name"], "run_command");
        assert_eq!(live_acts[1]["status"], "running");
    }
}
