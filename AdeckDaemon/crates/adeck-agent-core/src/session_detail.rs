//! Canonical turn builder, live-tail reconciler, and paginated `agents.detail`
//! serializer owned by `adeck-agent-core`.
//!
//! Produces the exact `RemoteAgentExecutionDetail` wire payload consumed by iOS,
//! Web, and macOS clients so local Agent session detail queries are answered
//! directly inside `adeck-daemon` with zero upper-layer session parsing.

use std::collections::HashMap;

use serde_json::{Value, json};

use crate::checklist::{self, SessionChecklist};
use crate::diffs::CodeDiffRecord;
use crate::ir::{THINKING_ACTIVITY_NAME, TokenUsage, TranscriptMessage};
use crate::prompt_helpers::{is_internal_user_text, strip_prompt_wrappers};
use crate::question::{self, PendingQuestion};
use crate::tools::ToolUseRecord;

pub const DEFAULT_LEGACY_MAX_PAYLOAD_BYTES: usize = 280_000;
pub const ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES: usize = 1_200_000;

const MAX_PROMPT_CHARS: usize = 12_000;
const MAX_RESPONSE_CHARS: usize = 24_000;
const MAX_TOOL_INPUT_CHARS: usize = 1_500;
const MAX_THINKING_CHARS: usize = 4_000;
const MAX_TOOL_OUTPUT_CHARS: usize = 3_000;
const MAX_DIFF_PATCH_CHARS: usize = 12_000;
const MAX_TOOLS_PER_TURN: usize = 48;
const MAX_DIFFS_PER_TURN: usize = 30;
const MAX_RESPONSES_PER_TURN: usize = 16;

/// One ordered live message reported by hooks or the mounted provider snapshot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LiveTailMessage {
    pub is_user: bool,
    pub text: String,
}

/// Request parameters for building a paginated `agents.detail` response.
#[derive(Debug, Clone)]
pub struct AgentDetailBuildParams<'a> {
    pub session_id: &'a str,
    pub working_directory: Option<&'a str>,
    pub messages: &'a [TranscriptMessage],
    pub tools: &'a [ToolUseRecord],
    pub diffs: &'a [CodeDiffRecord],
    pub token_usage: Option<&'a TokenUsage>,
    pub checklist: Option<&'a SessionChecklist>,
    pub live_tail: &'a [LiveTailMessage],
    pub is_live_running: bool,
    pub max_turns: usize,
    pub before_turn_index: Option<usize>,
    pub max_payload_bytes: usize,
    pub snapshot_revision: u64,
}

#[derive(Debug, Clone)]
struct NormalizedMessage {
    is_user: bool,
    text: String,
    turn_id: Option<String>,
    timestamp_secs: Option<f64>,
}

#[derive(Debug, Clone)]
struct TurnSegment {
    prompt: Option<String>,
    replies: Vec<String>,
}

#[derive(Debug, Clone)]
struct BuiltTurn {
    id: String,
    turn_id: Option<String>,
    prompt: Option<NormalizedMessage>,
    responses: Vec<NormalizedMessage>,
    tools: Vec<ToolUseRecord>,
    diffs: Vec<CodeDiffRecord>,
    checklist: Option<SessionChecklist>,
}

impl BuiltTurn {
    fn started_at(&self) -> Option<f64> {
        self.prompt
            .as_ref()
            .and_then(|p| p.timestamp_secs)
            .or_else(|| self.tools.iter().filter_map(|t| t.timestamp_secs).next())
            .or_else(|| self.responses.iter().filter_map(|r| r.timestamp_secs).next())
    }

    fn duration_secs(&self) -> Option<f64> {
        let mut min_ts = f64::INFINITY;
        let mut max_ts = f64::NEG_INFINITY;
        for ts in self
            .prompt
            .iter()
            .filter_map(|p| p.timestamp_secs)
            .chain(self.responses.iter().filter_map(|r| r.timestamp_secs))
            .chain(self.tools.iter().filter_map(|t| t.timestamp_secs))
            .chain(self.diffs.iter().filter_map(|d| d.timestamp_secs))
        {
            if ts.is_finite() {
                min_ts = min_ts.min(ts);
                max_ts = max_ts.max(ts);
            }
        }
        if min_ts.is_finite() && max_ts.is_finite() && max_ts >= min_ts {
            let delta = max_ts - min_ts;
            if delta > 0.0 {
                return Some(delta);
            }
        }
        None
    }
}

/// Builds a wire-compatible `RemoteAgentExecutionDetail` JSON object from parsed
/// on-disk transcript state plus optional live snapshot tail messages.
pub fn build_agent_detail_json(params: &AgentDetailBuildParams<'_>) -> Value {
    let mut normalized: Vec<NormalizedMessage> = Vec::with_capacity(params.messages.len());
    for msg in params.messages {
        let is_user = msg.role.eq_ignore_ascii_case("user");
        if !is_user && !msg.role.eq_ignore_ascii_case("assistant") {
            continue;
        }
        let text = if is_user {
            let cleaned = strip_prompt_wrappers(&msg.text);
            if cleaned.is_empty() || is_internal_user_text(&cleaned) {
                continue;
            }
            cleaned
        } else {
            let trimmed = msg.text.trim();
            if trimmed.is_empty() {
                continue;
            }
            trimmed.to_string()
        };
        normalized.push(NormalizedMessage {
            is_user,
            text,
            turn_id: msg.turn_id.clone(),
            timestamp_secs: msg.timestamp_secs,
        });
    }

    merge_live_tail(
        &mut normalized,
        params.tools,
        params.live_tail,
        params.is_live_running,
    );

    let per_turn_checklists = checklist::reduce_checklists_from_tools(params.tools);
    let mut all_turns = build_turns(
        &normalized,
        params.tools,
        params.diffs,
        &per_turn_checklists,
        params.checklist,
    );
    let _ = &mut all_turns;
    let end_index = params
        .before_turn_index
        .map(|b| b.min(all_turns.len()))
        .unwrap_or(all_turns.len());
    let is_tail_window = end_index == all_turns.len();
    let max_turns = params.max_turns.max(1);
    let slice_start = end_index.saturating_sub(max_turns);
    let selected_turns = &all_turns[slice_start..end_index];
    let budget = params.max_payload_bytes.max(64_000);

    let mut serialized_turns: Vec<Value> = Vec::with_capacity(selected_turns.len());
    let mut approx_bytes = 256usize;
    for (rev_idx, turn) in selected_turns.iter().rev().enumerate() {
        let is_latest = rev_idx == 0;
        let encoded = serialize_turn(turn, is_latest && is_tail_window && params.is_live_running);
        let size = serde_json::to_vec(&encoded).map(|b| b.len()).unwrap_or(4_096);
        if !serialized_turns.is_empty() && approx_bytes.saturating_add(size) > budget {
            break;
        }
        approx_bytes = approx_bytes.saturating_add(size);
        serialized_turns.push(encoded);
    }
    serialized_turns.reverse();

    let resolved_checklist = params
        .checklist
        .cloned()
        .or_else(|| per_turn_checklists.last().cloned());
    let pending_question = question::extract_pending_question(params.tools);

    let start_turn_index = end_index.saturating_sub(serialized_turns.len());
    let has_more = start_turn_index > 0;
    let content_signature = compute_content_signature(
        &normalized,
        params.tools,
        params.diffs,
        &per_turn_checklists,
        resolved_checklist.as_ref(),
        pending_question.as_ref(),
    );

    let mut obj = serde_json::Map::new();
    obj.insert("session_id".to_string(), json!(params.session_id));
    obj.insert("total_turns".to_string(), json!(all_turns.len()));
    obj.insert("start_turn_index".to_string(), json!(start_turn_index));
    obj.insert("has_more".to_string(), json!(has_more));
    obj.insert("turns".to_string(), Value::Array(serialized_turns));
    obj.insert(
        "snapshot_revision".to_string(),
        json!(params.snapshot_revision),
    );
    obj.insert("content_signature".to_string(), json!(content_signature));

    if let Some(cwd) = params.working_directory
        && cwd.starts_with('/')
        && !cwd.contains('\0')
    {
        obj.insert("working_directory".to_string(), json!(cwd));
    }

    if let Some(usage) = params.token_usage
        && usage.has_data()
    {
        let total = usage.input_tokens.saturating_add(usage.output_tokens);
        let mut usage_obj = serde_json::Map::new();
        usage_obj.insert("input_tokens".to_string(), json!(usage.input_tokens));
        usage_obj.insert("output_tokens".to_string(), json!(usage.output_tokens));
        usage_obj.insert("total_tokens".to_string(), json!(total));
        if usage.cached_input_tokens > 0 {
            usage_obj.insert(
                "cached_input_tokens".to_string(),
                json!(usage.cached_input_tokens),
            );
        }
        if usage.cache_write_tokens > 0 {
            usage_obj.insert(
                "cache_write_tokens".to_string(),
                json!(usage.cache_write_tokens),
            );
        }
        if usage.reasoning_tokens > 0 {
            usage_obj.insert(
                "reasoning_tokens".to_string(),
                json!(usage.reasoning_tokens),
            );
        }
        if usage.last_turn_input_tokens > 0 {
            usage_obj.insert(
                "last_turn_input_tokens".to_string(),
                json!(usage.last_turn_input_tokens),
            );
        }
        if usage.last_turn_cached_input_tokens > 0 {
            usage_obj.insert(
                "last_turn_cached_input_tokens".to_string(),
                json!(usage.last_turn_cached_input_tokens),
            );
        }
        if let Some(window) = usage.context_window
            && window > 0
        {
            usage_obj.insert("context_window".to_string(), json!(window));
        }
        if usage.call_count > 0 {
            usage_obj.insert("call_count".to_string(), json!(usage.call_count));
        }
        if usage.reports_cache {
            usage_obj.insert("reports_cache".to_string(), json!(true));
        }
        if let Some(ref model) = usage.model
            && !model.is_empty()
        {
            usage_obj.insert("model".to_string(), json!(model));
        }
        obj.insert("token_usage".to_string(), Value::Object(usage_obj));
    }

    if let Some(ref cl) = resolved_checklist
        && !cl.steps.is_empty()
        && let Ok(val) = serde_json::to_value(cl)
    {
        obj.insert("checklist".to_string(), val);
    }

    if let Some(ref pq) = pending_question
        && !pq.items.is_empty()
        && let Ok(val) = serde_json::to_value(pq)
    {
        obj.insert("pending_question".to_string(), val);
    }

    Value::Object(obj)
}

fn build_disk_segments(messages: &[NormalizedMessage]) -> Vec<TurnSegment> {
    let mut segments: Vec<TurnSegment> = Vec::new();
    for msg in messages {
        if msg.is_user {
            segments.push(TurnSegment {
                prompt: Some(msg.text.clone()),
                replies: Vec::new(),
            });
        } else if let Some(last) = segments.last_mut() {
            last.replies.push(msg.text.clone());
        } else {
            segments.push(TurnSegment {
                prompt: None,
                replies: vec![msg.text.clone()],
            });
        }
    }
    segments
}

fn build_live_segments(live_tail: &[LiveTailMessage]) -> Vec<TurnSegment> {
    let mut segments: Vec<TurnSegment> = Vec::new();
    for msg in live_tail {
        if msg.is_user {
            if is_internal_user_text(&msg.text) {
                continue;
            }
            let cleaned = strip_prompt_wrappers(&msg.text);
            if cleaned.is_empty() || is_internal_user_text(&cleaned) {
                continue;
            }
            segments.push(TurnSegment {
                prompt: Some(cleaned),
                replies: Vec::new(),
            });
        } else {
            let trimmed = msg.text.trim();
            if trimmed.is_empty() {
                continue;
            }
            if let Some(last) = segments.last_mut() {
                if last.replies.last().map(String::as_str) != Some(trimmed) {
                    last.replies.push(trimmed.to_string());
                }
            } else {
                segments.push(TurnSegment {
                    prompt: None,
                    replies: vec![trimmed.to_string()],
                });
            }
        }
    }
    segments
}

enum LiveAlignment {
    Stale,
    Aligned(usize),
}

fn align_live_segments(live: &[TurnSegment], disk: &[TurnSegment]) -> LiveAlignment {
    if disk.is_empty() {
        return LiveAlignment::Aligned(0);
    }
    let max_overlap = disk.len().min(live.len());
    for overlap in (1..=max_overlap).rev() {
        let disk_start = disk.len() - overlap;
        let mut prompts_ok = true;
        let mut replies_ok = true;
        let mut has_prompt_match = false;

        for k in 0..overlap {
            let d_seg = &disk[disk_start + k];
            let l_seg = &live[k];
            if let Some(ref l_prompt) = l_seg.prompt {
                if d_seg.prompt.as_deref() != Some(l_prompt.as_str()) {
                    prompts_ok = false;
                    break;
                }
                has_prompt_match = true;
            } else if overlap > 1 && k != 0 {
                prompts_ok = false;
                break;
            }

            if !d_seg.replies.is_empty() && !l_seg.replies.is_empty() {
                let any_overlap = l_seg.replies.iter().any(|lr| {
                    d_seg.replies.iter().any(|dr| {
                        dr == lr || dr.ends_with(lr.as_str()) || lr.ends_with(dr.as_str())
                    })
                });
                let is_tail = k + 1 == overlap;
                if !any_overlap && (!is_tail || overlap > 1) {
                    replies_ok = false;
                    break;
                }
            }
        }

        if prompts_ok && replies_ok && (has_prompt_match || overlap == 1) {
            return LiveAlignment::Aligned(overlap);
        }
    }

    if live.len() <= disk.len() && live.iter().all(|s| s.prompt.is_some()) {
        let max_start = disk.len() - live.len();
        for start in 0..max_start {
            if (0..live.len()).all(|k| disk[start + k].prompt == live[k].prompt) {
                return LiveAlignment::Stale;
            }
        }
    }

    LiveAlignment::Aligned(0)
}

fn matches_recorded_thinking(reply: &str, tools: &[ToolUseRecord]) -> bool {
    let candidate = normalize_thinking_sample(reply);
    if candidate.is_empty() {
        return false;
    }
    for tool in tools.iter().rev() {
        if !is_thinking_tool(&tool.name) {
            continue;
        }
        let thought = normalize_thinking_sample(&tool.input);
        if thought.is_empty() {
            continue;
        }
        if thought == candidate {
            return true;
        }
        let min_chars = candidate.chars().count().min(thought.chars().count());
        if min_chars >= 48
            && candidate
                .chars()
                .take(min_chars)
                .eq(thought.chars().take(min_chars))
        {
            return true;
        }
    }
    false
}

fn normalize_thinking_sample(text: &str) -> String {
    let mut trimmed = text.trim();
    while let Some(stripped) = trimmed.strip_suffix('…') {
        trimmed = stripped.trim();
    }
    trimmed.to_string()
}

fn replies_match(disk_reply: &str, live_reply: &str) -> bool {
    disk_reply == live_reply
        || disk_reply.ends_with(live_reply)
        || live_reply.ends_with(disk_reply)
}

/// Collapses consecutive same-prompt `live` segments that represent interim
/// wakeups/replies belonging to a single `disk` turn (for example Antigravity
/// background-task wakeups that re-emit the unchanged `UserPromptSubmit` prompt
/// before each interim status message).
///
/// Only runs when every earlier segment in a repeated-prompt run has at least
/// one reply already recorded inside the matching `disk` turn, ensuring
/// legitimate back-to-back identical user prompts are never collapsed.
fn collapse_live_wakeup_runs(live: &[TurnSegment], disk: &[TurnSegment]) -> Vec<TurnSegment> {
    if live.len() <= 1 || disk.is_empty() {
        return live.to_vec();
    }

    let mut best: Option<(usize, usize, Vec<TurnSegment>)> = None;

    for disk_start in 0..disk.len() {
        let mut li = 0usize;
        let mut di = disk_start;
        let mut collapsed: Vec<TurnSegment> = Vec::with_capacity(live.len());
        let mut merged_any = false;

        while di < disk.len() && li < live.len() {
            let d_seg = &disk[di];
            let Some(ref d_prompt) = d_seg.prompt else {
                break;
            };
            if live[li].prompt.as_deref() != Some(d_prompt.as_str()) {
                break;
            }

            // Collect maximal consecutive live segments with this exact prompt,
            // stopping before a run if the next disk turn also uses the same prompt
            // and the remaining live segments can align 1:1.
            let mut run_end = li + 1;
            let next_disk_same_prompt =
                di + 1 < disk.len() && disk[di + 1].prompt.as_deref() == Some(d_prompt.as_str());
            if !next_disk_same_prompt {
                while run_end < live.len()
                    && live[run_end].prompt.as_deref() == Some(d_prompt.as_str())
                {
                    run_end += 1;
                }
            }

            let run_len = run_end - li;
            if run_len > 1 {
                let is_last_disk_turn = di + 1 == disk.len();
                let earlier_covered = live[li..run_end - 1].iter().all(|seg| {
                    !seg.replies.is_empty()
                        && seg.replies.iter().all(|lr| {
                            d_seg.replies.iter().any(|dr| replies_match(dr, lr))
                        })
                });
                let last_covered = live[run_end - 1].replies.is_empty()
                    || live[run_end - 1].replies.iter().all(|lr| {
                        d_seg.replies.iter().any(|dr| replies_match(dr, lr))
                    });
                // For a non-terminal disk turn, every segment in the repeated-prompt
                // run must already exist inside `d_seg.replies`. For the latest disk
                // turn, allow the final segment to carry a brand-new unflushed reply.
                if !earlier_covered || (!is_last_disk_turn && !last_covered) {
                    break;
                }
                let mut combined_replies: Vec<String> = Vec::new();
                for seg in &live[li..run_end] {
                    for reply in &seg.replies {
                        if combined_replies.last().map(String::as_str) != Some(reply.as_str()) {
                            combined_replies.push(reply.clone());
                        }
                    }
                }
                collapsed.push(TurnSegment {
                    prompt: Some(d_prompt.clone()),
                    replies: combined_replies,
                });
                merged_any = true;
            } else {
                // Single segment match: keep existing reply compatibility check.
                if !d_seg.replies.is_empty() && !live[li].replies.is_empty() {
                    let any_overlap = live[li].replies.iter().any(|lr| {
                        d_seg.replies.iter().any(|dr| replies_match(dr, lr))
                    });
                    if !any_overlap && di + 1 != disk.len() {
                        break;
                    }
                }
                collapsed.push(live[li].clone());
            }

            li = run_end;
            di += 1;
        }

        if merged_any && !collapsed.is_empty() {
            let matched_disk_count = di - disk_start;
            let consumed_live = li;
            let tail_matches = di == disk.len() || consumed_live == live.len();
            if tail_matches {
                let mut full = collapsed;
                full.extend_from_slice(&live[consumed_live..]);
                let candidate = (matched_disk_count, consumed_live, full);
                if best
                    .as_ref()
                    .is_none_or(|(b_disk, b_live, _)| (candidate.0, candidate.1) > (*b_disk, *b_live))
                {
                    best = Some(candidate);
                }
            }
        }
    }

    best.map(|(_, _, segments)| segments)
        .unwrap_or_else(|| live.to_vec())
}

fn merge_live_tail(
    messages: &mut Vec<NormalizedMessage>,
    tools: &[ToolUseRecord],
    live_tail: &[LiveTailMessage],
    is_live_running: bool,
) {
    if live_tail.is_empty() {
        return;
    }
    let disk_turns = build_disk_segments(messages);
    let raw_live_turns = build_live_segments(live_tail);
    if raw_live_turns.is_empty() {
        return;
    }

    let live_turns = collapse_live_wakeup_runs(&raw_live_turns, &disk_turns);
    let matched = match align_live_segments(&live_turns, &disk_turns) {
        LiveAlignment::Stale => return,
        LiveAlignment::Aligned(n) => n,
    };

    if matched > 0
        && let Some(last_disk) = disk_turns.last()
    {
        let aligned_live = &live_turns[matched - 1];
        let last_turn_id = messages.last().and_then(|m| m.turn_id.clone());
        let committed_start = disk_turns.len().saturating_sub(matched);
        let mut existing_replies = last_disk.replies.clone();

        for reply in &aligned_live.replies {
            if matches_recorded_thinking(reply, tools) {
                continue;
            }
            if reply == "[回复完成]" && !existing_replies.is_empty() {
                continue;
            }
            if existing_replies
                .iter()
                .any(|e| e == reply || e.ends_with(reply.as_str()))
            {
                continue;
            }
            // Guard against stale hook replay from an earlier turn while a new turn is running.
            if existing_replies.is_empty() && disk_turns.len() > 1 {
                let drifted = disk_turns[..disk_turns.len() - 1]
                    .iter()
                    .enumerate()
                    .any(|(idx, earlier)| {
                        let in_earlier = earlier
                            .replies
                            .iter()
                            .any(|e| e == reply || e.ends_with(reply.as_str()));
                        if !in_earlier {
                            return false;
                        }
                        if idx >= committed_start && idx - committed_start < matched {
                            let earlier_live = &live_turns[idx - committed_start];
                            !earlier_live.replies.iter().any(|lr| {
                                lr == reply
                                    || lr.ends_with(reply.as_str())
                                    || reply.ends_with(lr.as_str())
                            })
                        } else {
                            is_live_running
                        }
                    });
                if drifted {
                    continue;
                }
            }
            messages.push(NormalizedMessage {
                is_user: false,
                text: reply.clone(),
                turn_id: last_turn_id.clone(),
                timestamp_secs: None,
            });
            existing_replies.push(reply.clone());
        }
    }

    for trailing in live_turns.iter().skip(matched) {
        if let Some(ref prompt) = trailing.prompt {
            messages.push(NormalizedMessage {
                is_user: true,
                text: prompt.clone(),
                turn_id: None,
                timestamp_secs: None,
            });
        }
        for reply in &trailing.replies {
            if matches_recorded_thinking(reply, tools) {
                continue;
            }
            messages.push(NormalizedMessage {
                is_user: false,
                text: reply.clone(),
                turn_id: None,
                timestamp_secs: None,
            });
        }
    }
}

fn build_turns(
    messages: &[NormalizedMessage],
    tools: &[ToolUseRecord],
    diffs: &[CodeDiffRecord],
    checklists: &[SessionChecklist],
    fallback_checklist: Option<&SessionChecklist>,
) -> Vec<BuiltTurn> {
    let mut turns: Vec<BuiltTurn> = Vec::new();
    let mut turn_index_by_id: HashMap<String, usize> = HashMap::new();

    for msg in messages {
        if msg.is_user {
            let idx = turns.len();
            let id = msg
                .turn_id
                .clone()
                .unwrap_or_else(|| format!("turn-{idx}"));
            if let Some(ref tid) = msg.turn_id {
                turn_index_by_id.insert(tid.clone(), idx);
            }
            turns.push(BuiltTurn {
                id,
                turn_id: msg.turn_id.clone(),
                prompt: Some(msg.clone()),
                responses: Vec::new(),
                tools: Vec::new(),
                diffs: Vec::new(),
                checklist: None,
            });
        } else {
            if turns.is_empty() {
                let id = msg
                    .turn_id
                    .clone()
                    .unwrap_or_else(|| "turn-0".to_string());
                if let Some(ref tid) = msg.turn_id {
                    turn_index_by_id.insert(tid.clone(), 0);
                }
                turns.push(BuiltTurn {
                    id,
                    turn_id: msg.turn_id.clone(),
                    prompt: None,
                    responses: Vec::new(),
                    tools: Vec::new(),
                    diffs: Vec::new(),
                    checklist: None,
                });
            }
            let last_idx = turns.len() - 1;
            if let Some(last) = turns.last_mut() {
                if last.turn_id.is_none()
                    && let Some(ref tid) = msg.turn_id
                {
                    last.turn_id = Some(tid.clone());
                    turn_index_by_id.insert(tid.clone(), last_idx);
                }
                last.responses.push(msg.clone());
            }
        }
    }

    if turns.is_empty() && (!tools.is_empty() || !diffs.is_empty()) {
        turns.push(BuiltTurn {
            id: "turn-0".to_string(),
            turn_id: None,
            prompt: None,
            responses: Vec::new(),
            tools: Vec::new(),
            diffs: Vec::new(),
            checklist: None,
        });
    }

    if turns.is_empty() {
        return turns;
    }

    let turn_starts: Vec<Option<f64>> = turns.iter().map(BuiltTurn::started_at).collect();
    let last_turn_idx = turns.len() - 1;

    let resolve_turn_idx = |item_turn_id: Option<&str>, item_ts: Option<f64>| -> usize {
        if let Some(tid) = item_turn_id
            && let Some(&idx) = turn_index_by_id.get(tid)
        {
            return idx;
        }
        if let Some(ts) = item_ts
            && ts.is_finite()
        {
            let mut best: Option<usize> = None;
            for (idx, start_opt) in turn_starts.iter().enumerate() {
                if let Some(start) = start_opt
                    && *start <= ts + 0.5
                {
                    best = Some(idx);
                }
            }
            if let Some(idx) = best {
                return idx;
            }
        }
        last_turn_idx
    };

    for tool in tools {
        let idx = resolve_turn_idx(tool.turn_id.as_deref(), tool.timestamp_secs);
        turns[idx].tools.push(tool.clone());
    }
    for diff in diffs {
        let idx = resolve_turn_idx(diff.turn_id.as_deref(), diff.timestamp_secs);
        turns[idx].diffs.push(diff.clone());
    }

    if !checklists.is_empty() {
        for cl in checklists {
            if cl.steps.is_empty() {
                continue;
            }
            let idx = resolve_turn_idx(cl.turn_id.as_deref(), cl.updated_at_secs);
            let mut anchored = cl.clone();
            if anchored.turn_id.is_none() {
                anchored.turn_id = Some(turns[idx].id.clone());
            }
            turns[idx].checklist = Some(anchored);
        }
    } else if let Some(cl) = fallback_checklist
        && !cl.steps.is_empty()
    {
        let idx = resolve_turn_idx(cl.turn_id.as_deref(), cl.updated_at_secs);
        let mut anchored = cl.clone();
        if anchored.turn_id.is_none() {
            anchored.turn_id = Some(turns[idx].id.clone());
        }
        turns[idx].checklist = Some(anchored);
    }

    turns
}

fn serialize_turn(turn: &BuiltTurn, is_turn_running: bool) -> Value {
    let diffs_slice = &turn.diffs[..turn.diffs.len().min(MAX_DIFFS_PER_TURN)];
    let tools_start = turn.tools.len().saturating_sub(MAX_TOOLS_PER_TURN);
    let tools_slice = &turn.tools[tools_start..];
    let resp_start = turn.responses.len().saturating_sub(MAX_RESPONSES_PER_TURN);
    let responses_slice = &turn.responses[resp_start..];

    let timeline = build_timeline(turn, responses_slice, tools_slice, is_turn_running);

    let mut obj = serde_json::Map::new();
    obj.insert("id".to_string(), json!(turn.id));
    obj.insert(
        "responses".to_string(),
        Value::Array(
            responses_slice
                .iter()
                .map(|r| json!(truncate_chars(&r.text, MAX_RESPONSE_CHARS)))
                .collect(),
        ),
    );
    obj.insert(
        "tools".to_string(),
        Value::Array(tools_slice.iter().map(serialize_tool).collect()),
    );
    obj.insert(
        "diffs".to_string(),
        Value::Array(diffs_slice.iter().map(serialize_diff).collect()),
    );
    obj.insert("timeline".to_string(), Value::Array(timeline));

    if let Some(ref prompt) = turn.prompt
        && !prompt.text.trim().is_empty()
    {
        obj.insert(
            "prompt".to_string(),
            json!(truncate_chars(&prompt.text, MAX_PROMPT_CHARS)),
        );
    }
    if let Some(dur) = turn.duration_secs() {
        obj.insert("duration".to_string(), json!(dur));
    }
    if let Some(ref cl) = turn.checklist
        && !cl.steps.is_empty()
        && let Ok(val) = serde_json::to_value(cl)
    {
        obj.insert("checklist".to_string(), val);
    }
    Value::Object(obj)
}

fn build_timeline(
    turn: &BuiltTurn,
    responses: &[NormalizedMessage],
    tools: &[ToolUseRecord],
    is_turn_running: bool,
) -> Vec<Value> {
    enum TimelineItem<'a> {
        Message(usize, &'a NormalizedMessage),
        Tool(&'a ToolUseRecord),
    }

    let has_msg_ts = responses.iter().any(|r| r.timestamp_secs.is_some());
    let has_tool_ts = tools.iter().any(|t| t.timestamp_secs.is_some());

    let mut items: Vec<(f64, u8, usize, TimelineItem<'_>)> =
        Vec::with_capacity(responses.len() + tools.len());
    if has_msg_ts && has_tool_ts {
        for (i, t) in tools.iter().enumerate() {
            items.push((
                t.timestamp_secs.unwrap_or(f64::MAX),
                0,
                i,
                TimelineItem::Tool(t),
            ));
        }
        for (i, m) in responses.iter().enumerate() {
            items.push((
                m.timestamp_secs.unwrap_or(f64::MAX),
                1,
                i,
                TimelineItem::Message(i, m),
            ));
        }
        items.sort_by(|a, b| {
            a.0.partial_cmp(&b.0)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| a.1.cmp(&b.1))
                .then_with(|| a.2.cmp(&b.2))
        });
    } else {
        for (i, t) in tools.iter().enumerate() {
            items.push((0.0, 0, i, TimelineItem::Tool(t)));
        }
        for (i, m) in responses.iter().enumerate() {
            items.push((1.0, 1, i, TimelineItem::Message(i, m)));
        }
    }

    let mut blocks: Vec<Value> = Vec::new();
    let mut pending_tools: Vec<&ToolUseRecord> = Vec::new();
    let mut group_idx = 0usize;

    let flush_tools = |pending: &mut Vec<&ToolUseRecord>,
                       blocks: &mut Vec<Value>,
                       group_idx: &mut usize,
                       running_group: bool| {
        if pending.is_empty() {
            return;
        }
        let mut min_ts = f64::INFINITY;
        let mut max_ts = f64::NEG_INFINITY;
        let mut any_running = running_group;
        for t in pending.iter() {
            if t.status.eq_ignore_ascii_case("running") {
                any_running = true;
            }
            if let Some(ts) = t.timestamp_secs
                && ts.is_finite()
            {
                min_ts = min_ts.min(ts);
                max_ts = max_ts.max(ts);
            }
        }
        let mut entry = serde_json::Map::new();
        entry.insert(
            "id".to_string(),
            json!(format!("{}-tools-{}", turn.id, *group_idx)),
        );
        entry.insert("kind".to_string(), json!("tool_group"));
        entry.insert(
            "tools".to_string(),
            Value::Array(pending.iter().map(|t| serialize_tool(t)).collect()),
        );
        entry.insert("is_running".to_string(), json!(any_running));
        if min_ts.is_finite() && max_ts.is_finite() && max_ts > min_ts {
            entry.insert("duration".to_string(), json!(max_ts - min_ts));
        }
        blocks.push(Value::Object(entry));
        *group_idx += 1;
        pending.clear();
    };

    for (_, _, _, item) in items {
        match item {
            TimelineItem::Tool(t) => pending_tools.push(t),
            TimelineItem::Message(msg_i, m) => {
                flush_tools(&mut pending_tools, &mut blocks, &mut group_idx, false);
                blocks.push(json!({
                    "id": format!("{}-msg-{msg_i}", turn.id),
                    "kind": "assistant_message",
                    "text": truncate_chars(&m.text, MAX_RESPONSE_CHARS),
                }));
            }
        }
    }
    flush_tools(
        &mut pending_tools,
        &mut blocks,
        &mut group_idx,
        is_turn_running,
    );
    blocks
}

fn is_thinking_tool(name: &str) -> bool {
    name.eq_ignore_ascii_case(THINKING_ACTIVITY_NAME)
        || name.eq_ignore_ascii_case("thinking")
        || name.eq_ignore_ascii_case("reasoning")
}

fn classify_tool_category(name: &str) -> &'static str {
    if is_thinking_tool(name) {
        return "thinking";
    }
    let lower = name.to_ascii_lowercase();
    if lower == "shell"
        || lower == "bash"
        || lower.contains("exec")
        || lower.contains("terminal")
        || lower.contains("command")
        || lower == "run"
    {
        return "command";
    }
    if lower == "read"
        || lower.contains("read_file")
        || lower.contains("view_file")
        || lower == "cat"
        || lower == "open_file"
    {
        return "read";
    }
    if lower == "grep"
        || lower == "glob"
        || lower.contains("search")
        || lower.contains("find")
        || lower == "ripgrep"
        || lower == "rg"
        || lower.contains("list_dir")
        || lower == "ls"
    {
        return "search";
    }
    if lower == "strreplace"
        || lower == "write"
        || lower == "edit"
        || lower == "delete"
        || lower == "delete_file"
        || lower == "remove_file"
        || lower.contains("patch")
        || lower.contains("write_file")
        || lower.contains("edit_file")
        || lower.contains("replace")
        || lower.contains("notebook")
    {
        return "edit";
    }
    "other"
}

fn summarize_tool(tool: &ToolUseRecord, category: &str) -> (String, Option<String>) {
    let trimmed = tool.input.trim();
    if category == "thinking" {
        let preview = if trimmed.is_empty() {
            None
        } else {
            let clean = first_line(trimmed).replace("**", "");
            let clean = clean.trim();
            if clean.is_empty() {
                None
            } else {
                Some(clean.to_string())
            }
        };
        return ("Thought".to_string(), preview);
    }

    if trimmed.starts_with('{')
        && let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(trimmed)
    {
        let get_str = |key: &str| {
            obj.get(key)
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
        };
        if let Some(desc) = get_str("description") {
            let sub = get_str("command")
                .or_else(|| get_str("file_path"))
                .or_else(|| get_str("path"))
                .or_else(|| get_str("pattern"))
                .map(ToString::to_string);
            return (desc.to_string(), sub);
        }
        if let Some(cmd) = get_str("command") {
            return (tool.name.clone(), Some(first_line(cmd)));
        }
        if let Some(path) = get_str("file_path").or_else(|| get_str("path")) {
            return (tool.name.clone(), Some(path.to_string()));
        }
        if let Some(pattern) = get_str("pattern").or_else(|| get_str("query")) {
            return (tool.name.clone(), Some(pattern.to_string()));
        }
    }

    if !trimmed.is_empty() {
        return (tool.name.clone(), Some(first_line(trimmed)));
    }
    (tool.name.clone(), None)
}

fn serialize_tool(tool: &ToolUseRecord) -> Value {
    let (category, title, subtitle) =
        if let Some(meta) = checklist::summarize_checklist_tool(&tool.name, &tool.input) {
            let title = match meta.kind.as_str() {
                "create" => meta
                    .task_id
                    .as_deref()
                    .map(|id| format!("Create task #{id}"))
                    .unwrap_or_else(|| "Create task".to_string()),
                "update" => meta
                    .task_id
                    .as_deref()
                    .map(|id| format!("Update task #{id}"))
                    .unwrap_or_else(|| "Update task".to_string()),
                _ => {
                    if meta.total > 0 {
                        format!("Steps · {}/{}", meta.completed, meta.total)
                    } else {
                        "Steps".to_string()
                    }
                }
            };
            ("plan", title, meta.active_title)
        } else {
            let cat = classify_tool_category(&tool.name);
            let (t, s) = summarize_tool(tool, cat);
            (cat, t, s)
        };
    let status = match tool.status.trim().to_ascii_lowercase().as_str() {
        "failed" | "error" => "failed",
        "running" | "in_progress" | "pending" => "running",
        _ => "completed",
    };
    let max_input = if category == "thinking" {
        MAX_THINKING_CHARS
    } else {
        MAX_TOOL_INPUT_CHARS
    };

    let mut obj = serde_json::Map::new();
    obj.insert("id".to_string(), json!(tool.id));
    obj.insert("name".to_string(), json!(tool.name));
    obj.insert("category".to_string(), json!(category));
    obj.insert("title".to_string(), json!(title));
    obj.insert(
        "input".to_string(),
        json!(truncate_chars(&tool.input, max_input)),
    );
    obj.insert("status".to_string(), json!(status));
    if let Some(sub) = subtitle.filter(|s| !s.is_empty()) {
        obj.insert("subtitle".to_string(), json!(truncate_chars(&sub, 240)));
    }
    if let Some(ref output) = tool.output
        && !output.is_empty()
    {
        obj.insert(
            "output".to_string(),
            json!(truncate_chars(output, MAX_TOOL_OUTPUT_CHARS)),
        );
    }
    Value::Object(obj)
}

fn serialize_diff(diff: &CodeDiffRecord) -> Value {
    json!({
        "id": diff.id,
        "file_path": diff.file_path,
        "patch": truncate_chars(&diff.patch, MAX_DIFF_PATCH_CHARS),
        "additions": diff.additions,
        "deletions": diff.deletions,
    })
}

fn first_line(text: &str) -> String {
    let line = text.lines().next().unwrap_or(text);
    truncate_chars(line, 200)
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    let mut chars = text.chars();
    let prefix: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        format!("{prefix}\n…")
    } else {
        prefix
    }
}

/// Deterministic 53-bit FNV-1a content signature safe across Rust, Swift `Int`,
/// and JavaScript `Number` without precision loss.
fn compute_content_signature(
    messages: &[NormalizedMessage],
    tools: &[ToolUseRecord],
    diffs: &[CodeDiffRecord],
    per_turn_checklists: &[SessionChecklist],
    checklist: Option<&SessionChecklist>,
    pending_question: Option<&PendingQuestion>,
) -> i64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    let mut feed = |bytes: &[u8]| {
        for &b in bytes {
            h ^= b as u64;
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
        h ^= 0xff;
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    };

    for m in messages {
        feed(if m.is_user { b"u" } else { b"a" });
        feed(m.text.as_bytes());
    }
    for t in tools {
        feed(t.id.as_bytes());
        feed(t.status.as_bytes());
        feed(t.input.as_bytes());
        if let Some(ref o) = t.output {
            feed(o.as_bytes());
        }
    }
    for d in diffs {
        feed(d.id.as_bytes());
        feed(d.file_path.as_bytes());
        feed(d.patch.as_bytes());
    }
    let mut feed_checklist = |cl: &SessionChecklist| {
        if cl.steps.is_empty() {
            return;
        }
        feed(b"checklist");
        if let Some(ref turn_id) = cl.turn_id {
            feed(turn_id.as_bytes());
        }
        if let Some(ref explanation) = cl.explanation {
            feed(explanation.as_bytes());
        }
        for step in &cl.steps {
            if let Some(ref id) = step.id {
                feed(id.as_bytes());
            }
            feed(step.title.as_bytes());
            if let Some(ref active) = step.active_form {
                feed(active.as_bytes());
            }
            let status_byte: &[u8] = match step.status {
                checklist::ChecklistStepStatus::Pending => b"pending",
                checklist::ChecklistStepStatus::InProgress => b"in_progress",
                checklist::ChecklistStepStatus::Completed => b"completed",
                checklist::ChecklistStepStatus::Failed => b"failed",
                checklist::ChecklistStepStatus::Skipped => b"skipped",
            };
            feed(status_byte);
        }
    };
    if !per_turn_checklists.is_empty() {
        for cl in per_turn_checklists {
            feed_checklist(cl);
        }
    } else if let Some(cl) = checklist {
        feed_checklist(cl);
    }
    if let Some(pq) = pending_question {
        feed(b"pending_question");
        feed(pq.tool_id.as_bytes());
        for item in &pq.items {
            feed(item.question.as_bytes());
            for opt in &item.options {
                feed(opt.label.as_bytes());
            }
        }
    }

    (h & 0x001F_FFFF_FFFF_FFFF) as i64
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn paginates_full_history_without_gaps_and_merges_live_tail() {
        let mut messages = Vec::new();
        for i in 0..45 {
            messages.push(TranscriptMessage {
                id: format!("u-{i}"),
                role: "user".to_string(),
                text: format!("Prompt {i}"),
                turn_id: Some(format!("turn-{i}")),
                timestamp_secs: Some(1000.0 + (i as f64) * 10.0),
                attachments: Vec::new(),
            });
            messages.push(TranscriptMessage {
                id: format!("a-{i}"),
                role: "assistant".to_string(),
                text: format!("Reply {i}"),
                turn_id: Some(format!("turn-{i}")),
                timestamp_secs: Some(1005.0 + (i as f64) * 10.0),
                attachments: Vec::new(),
            });
        }

        let tools = vec![ToolUseRecord {
            id: "tool-1".to_string(),
            name: "run_command".to_string(),
            input: r#"{"command":"ls -la"}"#.to_string(),
            output: Some("ok".to_string()),
            status: "completed".to_string(),
            turn_id: Some("turn-44".to_string()),
            timestamp_secs: Some(1442.0),
        }];

        let live_tail = vec![
            LiveTailMessage {
                is_user: true,
                text: "Prompt 44".to_string(),
            },
            LiveTailMessage {
                is_user: false,
                text: "Reply 44".to_string(),
            },
            LiveTailMessage {
                is_user: true,
                text: "Live prompt 45".to_string(),
            },
        ];

        let page1 = build_agent_detail_json(&AgentDetailBuildParams {
            session_id: "sess-1",
            working_directory: Some("/tmp/repo"),
            messages: &messages,
            tools: &tools,
            diffs: &[],
            token_usage: None,
            checklist: None,
            live_tail: &live_tail,
            is_live_running: true,
            max_turns: 20,
            before_turn_index: None,
            max_payload_bytes: ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES,
            snapshot_revision: 7,
        });

        assert_eq!(page1["total_turns"], 46);
        assert_eq!(page1["start_turn_index"], 26);
        assert_eq!(page1["has_more"], true);
        let turns1 = page1["turns"].as_array().unwrap();
        assert_eq!(turns1.len(), 20);
        assert_eq!(turns1[0]["prompt"], "Prompt 26");
        assert_eq!(turns1[18]["prompt"], "Prompt 44");
        assert_eq!(turns1[18]["tools"].as_array().unwrap().len(), 1);
        assert_eq!(turns1[19]["prompt"], "Live prompt 45");

        let page2 = build_agent_detail_json(&AgentDetailBuildParams {
            session_id: "sess-1",
            working_directory: Some("/tmp/repo"),
            messages: &messages,
            tools: &tools,
            diffs: &[],
            token_usage: None,
            checklist: None,
            live_tail: &live_tail,
            is_live_running: true,
            max_turns: 30,
            before_turn_index: Some(26),
            max_payload_bytes: ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES,
            snapshot_revision: 7,
        });
        assert_eq!(page2["total_turns"], 46);
        assert_eq!(page2["start_turn_index"], 0);
        assert_eq!(page2["has_more"], false);
        assert_eq!(page2["turns"].as_array().unwrap().len(), 26);
        assert_eq!(page2["turns"][0]["prompt"], "Prompt 0");
        assert_eq!(page2["turns"][25]["prompt"], "Prompt 25");

        let checklist_tools = vec![ToolUseRecord {
            id: "plan-1".to_string(),
            name: "update_steps".to_string(),
            input: r#"{"steps":[{"title":"Step 1","status":"done"},{"title":"Step 2","status":"in_progress"}]}"#.to_string(),
            output: Some("OK".to_string()),
            status: "completed".to_string(),
            turn_id: Some("turn-44".to_string()),
            timestamp_secs: Some(1443.0),
        }];
        let with_checklist = build_agent_detail_json(&AgentDetailBuildParams {
            session_id: "sess-1",
            working_directory: Some("/tmp/repo"),
            messages: &messages[88..],
            tools: &checklist_tools,
            diffs: &[],
            token_usage: None,
            checklist: None,
            live_tail: &[],
            is_live_running: true,
            max_turns: 10,
            before_turn_index: None,
            max_payload_bytes: ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES,
            snapshot_revision: 8,
        });
        assert_eq!(with_checklist["checklist"]["steps"].as_array().unwrap().len(), 2);
        assert_eq!(with_checklist["turns"][0]["tools"][0]["category"], "plan");
        assert_eq!(with_checklist["turns"][0]["tools"][0]["title"], "Steps · 1/2");
    }

    #[test]
    fn collapses_antigravity_background_wakeup_duplicate_prompts_without_merging_real_repeats() {
        // 1. Exact reproduction of Antigravity background-task wakeups:
        //    disk has 3 turns with 3 interim/final replies under U2, while live_tail
        //    re-emitted U2 before each reply. Result MUST stay at 3 turns.
        let disk_messages = vec![
            TranscriptMessage {
                id: "u1".to_string(),
                role: "user".to_string(),
                text: "Check cron".to_string(),
                turn_id: Some("agy-step-0".to_string()),
                timestamp_secs: Some(1.0),
                attachments: Vec::new(),
            },
            TranscriptMessage {
                id: "a1".to_string(),
                role: "assistant".to_string(),
                text: "Fixed cron".to_string(),
                turn_id: Some("agy-step-0".to_string()),
                timestamp_secs: Some(2.0),
                attachments: Vec::new(),
            },
            TranscriptMessage {
                id: "u2".to_string(),
                role: "user".to_string(),
                text: "Text truncated".to_string(),
                turn_id: Some("agy-step-10".to_string()),
                timestamp_secs: Some(10.0),
                attachments: Vec::new(),
            },
            TranscriptMessage {
                id: "a2a".to_string(),
                role: "assistant".to_string(),
                text: "Running repro".to_string(),
                turn_id: Some("agy-step-10".to_string()),
                timestamp_secs: Some(11.0),
                attachments: Vec::new(),
            },
            TranscriptMessage {
                id: "a2b".to_string(),
                role: "assistant".to_string(),
                text: "Running probes".to_string(),
                turn_id: Some("agy-step-10".to_string()),
                timestamp_secs: Some(12.0),
                attachments: Vec::new(),
            },
            TranscriptMessage {
                id: "a2c".to_string(),
                role: "assistant".to_string(),
                text: "Fixed truncation".to_string(),
                turn_id: Some("agy-step-10".to_string()),
                timestamp_secs: Some(13.0),
                attachments: Vec::new(),
            },
            TranscriptMessage {
                id: "u3".to_string(),
                role: "user".to_string(),
                text: "Why duplicate?".to_string(),
                turn_id: Some("agy-step-20".to_string()),
                timestamp_secs: Some(20.0),
                attachments: Vec::new(),
            },
        ];
        let live_tail = vec![
            LiveTailMessage { is_user: true, text: "Check cron".to_string() },
            LiveTailMessage { is_user: false, text: "Fixed cron".to_string() },
            LiveTailMessage { is_user: true, text: "Text truncated".to_string() },
            LiveTailMessage { is_user: false, text: "Running repro".to_string() },
            LiveTailMessage { is_user: true, text: "Text truncated".to_string() },
            LiveTailMessage { is_user: false, text: "Running probes".to_string() },
            LiveTailMessage { is_user: true, text: "Text truncated".to_string() },
            LiveTailMessage { is_user: false, text: "Fixed truncation".to_string() },
            LiveTailMessage { is_user: true, text: "Why duplicate?".to_string() },
        ];
        let detail = build_agent_detail_json(&AgentDetailBuildParams {
            session_id: "agy-dup",
            working_directory: Some("/tmp/repo"),
            messages: &disk_messages,
            tools: &[],
            diffs: &[],
            token_usage: None,
            checklist: None,
            live_tail: &live_tail,
            is_live_running: true,
            max_turns: 20,
            before_turn_index: None,
            max_payload_bytes: ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES,
            snapshot_revision: 1,
        });
        assert_eq!(detail["total_turns"], 3);
        let turns = detail["turns"].as_array().unwrap();
        assert_eq!(turns[0]["prompt"], "Check cron");
        assert_eq!(turns[1]["prompt"], "Text truncated");
        assert_eq!(turns[1]["responses"].as_array().unwrap().len(), 3);
        assert_eq!(turns[2]["prompt"], "Why duplicate?");

        // 2. Trailing unflushed reply inside the same repeated-prompt run attaches
        //    to the existing turn without duplicating the prompt.
        let disk_lagging = &disk_messages[..5]; // U1->A1, U2->[A2a, A2b]
        let live_with_extra = &live_tail[..8]; // U1->A1, U2->A2a, U2->A2b, U2->A2c
        let lagging_detail = build_agent_detail_json(&AgentDetailBuildParams {
            session_id: "agy-dup",
            working_directory: Some("/tmp/repo"),
            messages: disk_lagging,
            tools: &[],
            diffs: &[],
            token_usage: None,
            checklist: None,
            live_tail: live_with_extra,
            is_live_running: true,
            max_turns: 20,
            before_turn_index: None,
            max_payload_bytes: ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES,
            snapshot_revision: 2,
        });
        assert_eq!(lagging_detail["total_turns"], 2);
        let l_turns = lagging_detail["turns"].as_array().unwrap();
        assert_eq!(l_turns[1]["responses"].as_array().unwrap().len(), 3);
        assert_eq!(l_turns[1]["responses"][2], "Fixed truncation");

        // 3. Legitimate back-to-back identical user prompts ("continue") remain separate.
        let repeat_disk = vec![
            TranscriptMessage {
                id: "r1".to_string(),
                role: "user".to_string(),
                text: "continue".to_string(),
                turn_id: Some("t1".to_string()),
                timestamp_secs: Some(1.0),
                attachments: Vec::new(),
            },
            TranscriptMessage {
                id: "ra1".to_string(),
                role: "assistant".to_string(),
                text: "Done part 1".to_string(),
                turn_id: Some("t1".to_string()),
                timestamp_secs: Some(2.0),
                attachments: Vec::new(),
            },
        ];
        let repeat_live = vec![
            LiveTailMessage { is_user: true, text: "continue".to_string() },
            LiveTailMessage { is_user: false, text: "Done part 1".to_string() },
            LiveTailMessage { is_user: true, text: "continue".to_string() },
            LiveTailMessage { is_user: false, text: "Done part 2".to_string() },
        ];
        // Note: `repeat_disk` only has 1 turn while `repeat_live` has a brand-new reply
        // on the terminal turn; for a real second "continue" turn with its own reply,
        // once both are on disk (2 turns), strict alignment keeps both turns separate.
        let repeat_disk_2 = vec![
            repeat_disk[0].clone(),
            repeat_disk[1].clone(),
            TranscriptMessage {
                id: "r2".to_string(),
                role: "user".to_string(),
                text: "continue".to_string(),
                turn_id: Some("t2".to_string()),
                timestamp_secs: Some(3.0),
                attachments: Vec::new(),
            },
            TranscriptMessage {
                id: "ra2".to_string(),
                role: "assistant".to_string(),
                text: "Done part 2".to_string(),
                turn_id: Some("t2".to_string()),
                timestamp_secs: Some(4.0),
                attachments: Vec::new(),
            },
        ];
        let repeat_detail = build_agent_detail_json(&AgentDetailBuildParams {
            session_id: "repeat",
            working_directory: Some("/tmp/repo"),
            messages: &repeat_disk_2,
            tools: &[],
            diffs: &[],
            token_usage: None,
            checklist: None,
            live_tail: &repeat_live,
            is_live_running: false,
            max_turns: 20,
            before_turn_index: None,
            max_payload_bytes: ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES,
            snapshot_revision: 3,
        });
        assert_eq!(repeat_detail["total_turns"], 2);
    }

    #[test]
    fn content_signature_changes_when_checklist_updates() {
        let messages = vec![TranscriptMessage {
            id: "u1".to_string(),
            role: "user".to_string(),
            text: "Audit memory leaks".to_string(),
            turn_id: Some("agy-step-1024".to_string()),
            timestamp_secs: Some(100.0),
            attachments: Vec::new(),
        }];
        let make_checklist = |done_count: usize| SessionChecklist {
            steps: (0..5)
                .map(|i| checklist::ChecklistStep {
                    id: Some(format!("{}", i + 1)),
                    title: format!("Step {}", i + 1),
                    active_form: None,
                    status: if i < done_count {
                        checklist::ChecklistStepStatus::Completed
                    } else if i == done_count {
                        checklist::ChecklistStepStatus::InProgress
                    } else {
                        checklist::ChecklistStepStatus::Pending
                    },
                    priority: None,
                })
                .collect(),
            explanation: None,
            source_tool: Some("update_steps".to_string()),
            turn_id: Some("agy-step-1024".to_string()),
            updated_at_secs: Some(110.0),
        };

        let cl_none = build_agent_detail_json(&AgentDetailBuildParams {
            session_id: "sess-cl",
            working_directory: Some("/tmp/repo"),
            messages: &messages,
            tools: &[],
            diffs: &[],
            token_usage: None,
            checklist: None,
            live_tail: &[],
            is_live_running: true,
            max_turns: 5,
            before_turn_index: None,
            max_payload_bytes: ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES,
            snapshot_revision: 1,
        });
        let cl_2 = make_checklist(2);
        let cl_3 = make_checklist(3);
        let detail_2 = build_agent_detail_json(&AgentDetailBuildParams {
            session_id: "sess-cl",
            working_directory: Some("/tmp/repo"),
            messages: &messages,
            tools: &[],
            diffs: &[],
            token_usage: None,
            checklist: Some(&cl_2),
            live_tail: &[],
            is_live_running: true,
            max_turns: 5,
            before_turn_index: None,
            max_payload_bytes: ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES,
            snapshot_revision: 1,
        });
        let detail_3 = build_agent_detail_json(&AgentDetailBuildParams {
            session_id: "sess-cl",
            working_directory: Some("/tmp/repo"),
            messages: &messages,
            tools: &[],
            diffs: &[],
            token_usage: None,
            checklist: Some(&cl_3),
            live_tail: &[],
            is_live_running: true,
            max_turns: 5,
            before_turn_index: None,
            max_payload_bytes: ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES,
            snapshot_revision: 1,
        });

        assert_ne!(cl_none["content_signature"], detail_2["content_signature"]);
        assert_ne!(detail_2["content_signature"], detail_3["content_signature"]);
        assert_eq!(detail_3["checklist"]["steps"].as_array().unwrap().len(), 5);
        assert_eq!(
            detail_3["turns"][0]["checklist"]["steps"]
                .as_array()
                .unwrap()
                .len(),
            5
        );
    }

    #[test]
    fn preserves_distinct_per_turn_checklists_inline_across_turns() {
        let messages = vec![
            TranscriptMessage {
                id: "u1".to_string(),
                role: "user".to_string(),
                text: "First task".to_string(),
                turn_id: Some("turn-1".to_string()),
                timestamp_secs: Some(100.0),
                attachments: Vec::new(),
            },
            TranscriptMessage {
                id: "a1".to_string(),
                role: "assistant".to_string(),
                text: "First done".to_string(),
                turn_id: Some("turn-1".to_string()),
                timestamp_secs: Some(110.0),
                attachments: Vec::new(),
            },
            TranscriptMessage {
                id: "u2".to_string(),
                role: "user".to_string(),
                text: "Follow up question".to_string(),
                turn_id: Some("turn-2".to_string()),
                timestamp_secs: Some(120.0),
                attachments: Vec::new(),
            },
            TranscriptMessage {
                id: "a2".to_string(),
                role: "assistant".to_string(),
                text: "Answered".to_string(),
                turn_id: Some("turn-2".to_string()),
                timestamp_secs: Some(125.0),
                attachments: Vec::new(),
            },
            TranscriptMessage {
                id: "u3".to_string(),
                role: "user".to_string(),
                text: "Second task".to_string(),
                turn_id: Some("turn-3".to_string()),
                timestamp_secs: Some(130.0),
                attachments: Vec::new(),
            },
        ];
        let tools = vec![
            ToolUseRecord {
                id: "tc-1".to_string(),
                name: "update_steps".to_string(),
                input: r#"{"steps":[{"title":"Build iOS","status":"done"}]}"#.to_string(),
                output: None,
                status: "completed".to_string(),
                turn_id: Some("turn-1".to_string()),
                timestamp_secs: Some(105.0),
            },
            ToolUseRecord {
                id: "tc-2".to_string(),
                name: "update_steps".to_string(),
                input: r#"{"steps":[{"title":"Fix Alt+M","status":"in_progress"}]}"#.to_string(),
                output: None,
                status: "completed".to_string(),
                turn_id: Some("turn-3".to_string()),
                timestamp_secs: Some(135.0),
            },
        ];

        let detail = build_agent_detail_json(&AgentDetailBuildParams {
            session_id: "sess-multi-cl",
            working_directory: Some("/tmp/repo"),
            messages: &messages,
            tools: &tools,
            diffs: &[],
            token_usage: None,
            checklist: None,
            live_tail: &[],
            is_live_running: true,
            max_turns: 5,
            before_turn_index: None,
            max_payload_bytes: ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES,
            snapshot_revision: 2,
        });

        assert_eq!(detail["turns"][0]["checklist"]["steps"][0]["title"], "Build iOS");
        assert!(detail["turns"][1].get("checklist").is_none());
        assert_eq!(detail["turns"][2]["checklist"]["steps"][0]["title"], "Fix Alt+M");
        assert_eq!(detail["checklist"]["turn_id"], "turn-3");
    }

    #[test]
    fn emits_untruncated_pending_question_and_updates_signature_when_answered() {
        let messages = vec![TranscriptMessage {
            id: "u1".to_string(),
            role: "user".to_string(),
            text: "Release".to_string(),
            turn_id: Some("agy-step-1".to_string()),
            timestamp_secs: Some(100.0),
            attachments: Vec::new(),
        }];
        let long_option = format!("(Recommended) {}", "Detailed release option ".repeat(80));
        let ask_input = serde_json::json!({
            "questions": serde_json::json!([
                {
                    "is_multi_select": false,
                    "question": "Scope?",
                    "options": [long_option, "Both repos"]
                },
                {
                    "is_multi_select": true,
                    "question": "Targets?",
                    "options": ["macOS DMG", "Linux musl", "Sparkle appcast"]
                }
            ]).to_string()
        })
        .to_string();
        assert!(ask_input.len() > MAX_TOOL_INPUT_CHARS);

        let running_tool = ToolUseRecord {
            id: "agy-tool-2-0".to_string(),
            name: "ask_question".to_string(),
            input: ask_input.clone(),
            output: None,
            status: "running".to_string(),
            turn_id: Some("agy-step-1".to_string()),
            timestamp_secs: Some(102.0),
        };
        let detail_open = build_agent_detail_json(&AgentDetailBuildParams {
            session_id: "sess-q",
            working_directory: Some("/tmp/repo"),
            messages: &messages,
            tools: std::slice::from_ref(&running_tool),
            diffs: &[],
            token_usage: None,
            checklist: None,
            live_tail: &[],
            is_live_running: true,
            max_turns: 5,
            before_turn_index: None,
            max_payload_bytes: ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES,
            snapshot_revision: 1,
        });
        assert_eq!(detail_open["pending_question"]["tool_id"], "agy-tool-2-0");
        assert_eq!(detail_open["pending_question"]["items"].as_array().unwrap().len(), 2);
        assert_eq!(
            detail_open["pending_question"]["items"][1]["is_multi_select"],
            true
        );

        let mut answered_tool = running_tool;
        answered_tool.status = "completed".to_string();
        answered_tool.output = Some("Answered".to_string());
        let detail_closed = build_agent_detail_json(&AgentDetailBuildParams {
            session_id: "sess-q",
            working_directory: Some("/tmp/repo"),
            messages: &messages,
            tools: std::slice::from_ref(&answered_tool),
            diffs: &[],
            token_usage: None,
            checklist: None,
            live_tail: &[],
            is_live_running: true,
            max_turns: 5,
            before_turn_index: None,
            max_payload_bytes: ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES,
            snapshot_revision: 2,
        });
        assert!(detail_closed.get("pending_question").is_none());
        assert_ne!(
            detail_open["content_signature"],
            detail_closed["content_signature"]
        );
    }

    #[test]
    fn serializes_context_window_and_cache_fields_in_token_usage() {
        let usage = TokenUsage {
            input_tokens: 36_315_200,
            output_tokens: 412_408,
            cached_input_tokens: 30_500_000,
            cache_write_tokens: 240_000,
            reasoning_tokens: 18_500,
            last_turn_input_tokens: 128_430,
            last_turn_cached_input_tokens: 108_200,
            context_window: Some(200_000),
            model: Some("claude-sonnet-4-6".to_string()),
            call_count: 14,
            reports_cache: true,
        };
        let detail = build_agent_detail_json(&AgentDetailBuildParams {
            session_id: "sess-usage",
            working_directory: Some("/tmp/repo"),
            messages: &[],
            tools: &[],
            diffs: &[],
            token_usage: Some(&usage),
            checklist: None,
            live_tail: &[],
            is_live_running: false,
            max_turns: 5,
            before_turn_index: None,
            max_payload_bytes: ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES,
            snapshot_revision: 1,
        });

        let tu = &detail["token_usage"];
        assert_eq!(tu["input_tokens"], 36_315_200);
        assert_eq!(tu["output_tokens"], 412_408);
        assert_eq!(tu["total_tokens"], 36_727_608);
        assert_eq!(tu["cached_input_tokens"], 30_500_000);
        assert_eq!(tu["cache_write_tokens"], 240_000);
        assert_eq!(tu["reasoning_tokens"], 18_500);
        assert_eq!(tu["last_turn_input_tokens"], 128_430);
        assert_eq!(tu["last_turn_cached_input_tokens"], 108_200);
        assert_eq!(tu["context_window"], 200_000);
        assert_eq!(tu["call_count"], 14);
        assert_eq!(tu["reports_cache"], true);
        assert_eq!(tu["model"], "claude-sonnet-4-6");
    }
}
