use std::fs::File;
use std::io::{BufRead, BufReader};
use std::path::Path;

use crate::driver::{
    AgentDriver, StreamDecoder, StreamState, TranscriptParser, json_non_empty_str, json_u64,
    json_value_to_compact_string, parse_timestamp_secs,
};
use crate::ir::{
    CanonicalEvent, MAX_ACTIVITY_INPUT_CHARS, MAX_ACTIVITY_OUTPUT_CHARS, StreamFinishResult,
    SubagentEvent, TokenUsage, TranscriptDocument, TranscriptMessage, UsageTurn,
};
use crate::manifest::AgentDescriptor;

pub struct AntigravityDriver {
    descriptor: AgentDescriptor,
    transcript_parser: AntigravityTranscriptParser,
}

impl AntigravityDriver {
    pub fn new(descriptor: AgentDescriptor) -> Self {
        Self {
            descriptor,
            transcript_parser: AntigravityTranscriptParser,
        }
    }
}

impl AgentDriver for AntigravityDriver {
    fn id(&self) -> &str {
        &self.descriptor.id
    }

    fn descriptor(&self) -> &AgentDescriptor {
        &self.descriptor
    }

    fn create_stream_decoder(&self) -> Box<dyn StreamDecoder> {
        Box::new(AntigravityStreamDecoder::new())
    }

    fn transcript_parser(&self) -> Option<&dyn TranscriptParser> {
        Some(&self.transcript_parser)
    }
}

pub struct AntigravityStreamDecoder {
    state: StreamState,
    active_step: Option<i64>,
    saw_step_usage: bool,
}

impl AntigravityStreamDecoder {
    pub fn new() -> Self {
        Self {
            state: StreamState::new("antigravity"),
            active_step: None,
            saw_step_usage: false,
        }
    }

    fn record_usage_object(
        &mut self,
        container: &serde_json::Value,
        is_step: bool,
        out: &mut Vec<CanonicalEvent>,
    ) {
        let raw = container
            .get("usage")
            .or_else(|| container.get("usage_metadata"))
            .or_else(|| container.get("usageMetadata"))
            .or_else(|| container.get("token_usage"))
            .or_else(|| container.get("stats"))
            .unwrap_or(container);

        let uncached =
            json_u64(raw, &["input_tokens", "inputTokens", "prompt_tokens", "promptTokenCount"])
                .unwrap_or(0);
        let output = json_u64(
            raw,
            &[
                "output_tokens",
                "outputTokens",
                "completion_tokens",
                "candidatesTokenCount",
            ],
        )
        .unwrap_or(0);
        let cache_read = json_u64(
            raw,
            &[
                "cache_read_tokens",
                "cacheReadTokens",
                "cache_read_input_tokens",
                "cached_input_tokens",
                "cachedContentTokenCount",
            ],
        );
        let cache_write = json_u64(
            raw,
            &[
                "cache_write_tokens",
                "cacheWriteTokens",
                "cache_creation_input_tokens",
            ],
        )
        .unwrap_or(0);
        let reasoning = json_u64(raw, &["reasoning_tokens", "reasoningTokens"]).unwrap_or(0);
        let cw = json_u64(raw, &["context_window", "contextWindow"]);
        let model = json_non_empty_str(container, &["model"])
            .or_else(|| json_non_empty_str(raw, &["model"]));

        let total_input = uncached
            .saturating_add(cache_read.unwrap_or(0))
            .saturating_add(cache_write);
        if total_input == 0 && output == 0 && cache_read.is_none() && cw.is_none() {
            if let Some(m) = model
                && self.state.usage.model.is_none()
            {
                self.state.usage.model = Some(m.to_string());
            }
            return;
        }

        let prev = self.state.usage.clone();
        if let Some(m) = model {
            self.state.usage.model = Some(m.to_string());
        }
        if let Some(cw) = cw.filter(|&w| w > 0) {
            self.state.usage.context_window = Some(cw);
        }

        if is_step {
            self.saw_step_usage = true;
            self.state.usage.input_tokens =
                self.state.usage.input_tokens.saturating_add(total_input);
            self.state.usage.output_tokens = self.state.usage.output_tokens.saturating_add(output);
            self.state.usage.cache_write_tokens =
                self.state.usage.cache_write_tokens.saturating_add(cache_write);
            self.state.usage.reasoning_tokens =
                self.state.usage.reasoning_tokens.saturating_add(reasoning);
            self.state.usage.call_count = self.state.usage.call_count.saturating_add(1);
            if total_input > 0 {
                self.state.usage.last_turn_input_tokens = total_input;
                self.state.usage.last_turn_cached_input_tokens = cache_read.unwrap_or(0);
            }
            if let Some(cr) = cache_read {
                self.state.usage.cached_input_tokens =
                    self.state.usage.cached_input_tokens.saturating_add(cr);
                self.state.usage.reports_cache = true;
            }
        } else {
            // Final `result` totals: overwrite cumulative totals but preserve last-turn context if steps ran.
            self.state.usage.input_tokens = total_input;
            self.state.usage.output_tokens = output;
            self.state.usage.cache_write_tokens = cache_write;
            self.state.usage.reasoning_tokens = reasoning;
            if !self.saw_step_usage
                && total_input > 0
                && self
                    .state
                    .usage
                    .context_window
                    .is_none_or(|w| w == 0 || total_input <= w)
            {
                self.state.usage.last_turn_input_tokens = total_input;
                self.state.usage.last_turn_cached_input_tokens = cache_read.unwrap_or(0);
            }
            if let Some(cr) = cache_read {
                self.state.usage.cached_input_tokens = cr;
                self.state.usage.reports_cache = true;
            }
        }
        self.state.emit_usage_if_changed(&prev, out);
    }

    fn consume_json(&mut self, val: &serde_json::Value) -> Vec<CanonicalEvent> {
        let mut out = Vec::new();
        self.state.capture_session_id(
            val.get("conversation_id")
                .or_else(|| val.get("session_id"))
                .or_else(|| val.get("init").and_then(|i| i.get("conversation_id")))
                .or_else(|| val.get("step_update").and_then(|u| u.get("conversation_id")))
                .or_else(|| val.get("result").and_then(|r| r.get("conversation_id")))
                .and_then(|v| v.as_str()),
            &mut out,
        );

        if let Some(event) = val.get("event").and_then(|v| v.as_str()) {
            match event {
                "init" => {
                    if let Some(init) = val.get("init") {
                        if let Some(model) = json_non_empty_str(init, &["model"]) {
                            self.state.usage.model = Some(model.to_string());
                        }
                        if let Some(arr) = init.get("tools").and_then(|v| v.as_array()) {
                            let tools: Vec<String> = arr
                                .iter()
                                .filter_map(|v| v.as_str().map(str::to_string))
                                .collect();
                            out.push(CanonicalEvent::AvailableTools { tools });
                        }
                    }
                }
                "step_update" => {
                    if let Some(update) = val.get("step_update") {
                        self.record_usage_object(update, true, &mut out);

                        let step_type = update
                            .get("step_type")
                            .and_then(|v| v.as_str())
                            .unwrap_or("");
                        let step_idx = update
                            .get("step_index")
                            .and_then(|v| v.as_i64())
                            .unwrap_or(0);
                        let tool_info = update.get("tool_info");
                        let tool_error = tool_info
                            .and_then(|ti| ti.get("error"))
                            .filter(|v| !v.is_null());
                        // Real `agy --output-format stream-json` emits `state` (`RUNNING`/`DONE`/`ERROR`);
                        // fall back to `status` for compatibility with older/test fixtures.
                        let step_status = update
                            .get("state")
                            .or_else(|| update.get("status"))
                            .and_then(|v| v.as_str())
                            .unwrap_or("");
                        let mapped_status = if tool_error.is_some()
                            || step_status.eq_ignore_ascii_case("ERROR")
                            || step_status.eq_ignore_ascii_case("FAILED")
                            || step_status.eq_ignore_ascii_case("CANCELED")
                            || step_status.eq_ignore_ascii_case("CANCELLED")
                        {
                            "failed"
                        } else if step_status.eq_ignore_ascii_case("DONE")
                            || step_status.eq_ignore_ascii_case("COMPLETED")
                            || step_status.eq_ignore_ascii_case("SUCCESS")
                        {
                            "completed"
                        } else {
                            "running"
                        };

                        if step_type == "agent_response" {
                            if let Some(delta) = update.get("text_delta").and_then(|v| v.as_str())
                                && !delta.is_empty()
                            {
                                if let Some(prev) = self.active_step
                                    && prev != step_idx
                                    && !self.state.accumulated.trim().is_empty()
                                    && !self.state.accumulated.ends_with("\n\n")
                                {
                                    self.state.append_delta("\n\n", &mut out);
                                }
                                self.active_step = Some(step_idx);
                                self.state.append_delta(delta, &mut out);
                            }
                        } else if step_type.contains("think")
                            || step_type.contains("thought")
                            || step_type.contains("reason")
                        {
                            let text = update
                                .get("text")
                                .or_else(|| update.get("text_delta"))
                                .and_then(|v| v.as_str())
                                .map(ToString::to_string);
                            self.state.upsert_thinking(
                                format!("agy-step-{step_idx}"),
                                text,
                                mapped_status,
                                &mut out,
                            );
                            if mapped_status == "running" {
                                self.state.emit_status("Thinking…".to_string(), &mut out);
                            }
                        } else if !step_type.is_empty() {
                            let tool_name = tool_info
                                .and_then(|ti| ti.get("name"))
                                .and_then(|v| v.as_str())
                                .filter(|s| !s.is_empty())
                                .or_else(|| {
                                    update
                                        .get("tool_name")
                                        .or_else(|| update.get("name"))
                                        .and_then(|v| v.as_str())
                                });
                            if let Some(tool) = tool_name.filter(|s| !s.is_empty()) {
                                let input = tool_info
                                    .and_then(|ti| ti.get("parameters"))
                                    .filter(|v| !v.is_null())
                                    .or_else(|| update.get("input"))
                                    .or_else(|| update.get("arguments"))
                                    .map(|v| {
                                        json_value_to_compact_string(v, MAX_ACTIVITY_INPUT_CHARS)
                                    });
                                let output = tool_info
                                    .and_then(|ti| ti.get("output"))
                                    .filter(|v| !v.is_null())
                                    .or_else(|| update.get("output"))
                                    .or_else(|| update.get("result"))
                                    .map(|v| {
                                        json_value_to_compact_string(v, MAX_ACTIVITY_OUTPUT_CHARS)
                                    })
                                    .or_else(|| {
                                        tool_error.map(|err| {
                                            err.get("message")
                                                .and_then(|m| m.as_str())
                                                .map(ToString::to_string)
                                                .unwrap_or_else(|| {
                                                    json_value_to_compact_string(
                                                        err,
                                                        MAX_ACTIVITY_OUTPUT_CHARS,
                                                    )
                                                })
                                        })
                                    });
                                let act_id = format!("agy-step-{step_idx}");
                                if tool.eq_ignore_ascii_case("invoke_subagent")
                                    || tool.to_ascii_lowercase().contains("subagent")
                                {
                                    self.state.emit_subagent(
                                        SubagentEvent {
                                            id: act_id.clone(),
                                            name: Some(tool.to_string()),
                                            description: input.clone(),
                                            status: mapped_status.to_string(),
                                        },
                                        &mut out,
                                    );
                                }
                                self.state.upsert_activity(
                                    act_id,
                                    Some(tool),
                                    input,
                                    output,
                                    mapped_status,
                                    &mut out,
                                );
                                if mapped_status == "running" {
                                    self.state.emit_status(format!("Running {tool}…"), &mut out);
                                }
                            } else if step_type.contains("tool") || step_type.contains("command") {
                                self.state.upsert_activity(
                                    format!("agy-step-{step_idx}"),
                                    Some(step_type),
                                    None,
                                    None,
                                    mapped_status,
                                    &mut out,
                                );
                                if mapped_status == "running" {
                                    self.state
                                        .emit_status(format!("Running {step_type}…"), &mut out);
                                }
                            }
                        }
                    }
                }
                "result" => {
                    if let Some(result) = val.get("result") {
                        self.record_usage_object(result, false, &mut out);
                        let status = result
                            .get("status")
                            .and_then(|v| v.as_str())
                            .unwrap_or("");
                        if !status.is_empty() && !status.eq_ignore_ascii_case("SUCCESS") {
                            if let Some(err) = result
                                .get("error")
                                .or_else(|| result.get("message"))
                                .and_then(|v| v.as_str())
                                .filter(|s| !s.trim().is_empty())
                            {
                                self.state.emit_error(err.to_string(), &mut out);
                            }
                        }
                        if self.state.accumulated.trim().is_empty()
                            && let Some(res) = result.get("response").and_then(|v| v.as_str())
                            && !res.trim().is_empty()
                        {
                            self.state.append_delta(res.trim(), &mut out);
                        }
                    } else {
                        self.record_usage_object(val, false, &mut out);
                    }
                }
                other => {
                    self.state.unknown_events.record(other);
                }
            }
        } else {
            // Legacy single-JSON object `{ "conversation_id": ..., "response": ..., "usage": ... }`.
            self.record_usage_object(val, false, &mut out);
            if self.state.accumulated.trim().is_empty()
                && let Some(res) = val.get("response").and_then(|v| v.as_str())
                && !res.trim().is_empty()
            {
                self.state.append_delta(res.trim(), &mut out);
            } else if let Some(err) = val
                .get("error")
                .or_else(|| val.get("message"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
            {
                self.state.emit_error(err.to_string(), &mut out);
            }
        }
        out
    }
}

impl Default for AntigravityStreamDecoder {
    fn default() -> Self {
        Self::new()
    }
}

impl StreamDecoder for AntigravityStreamDecoder {
    fn push_chunk(&mut self, chunk: &str) -> Vec<CanonicalEvent> {
        if !chunk.is_empty() {
            self.state.raw_stdout.push_str(chunk);
        }
        Vec::new()
    }

    fn push_line(&mut self, line: &str) -> Vec<CanonicalEvent> {
        self.state.record_raw_line(line);
        let trimmed = line.trim();
        if !trimmed.starts_with('{') {
            return Vec::new();
        }
        let Ok(val) = serde_json::from_str::<serde_json::Value>(trimmed) else {
            return Vec::new();
        };
        self.consume_json(&val)
    }

    fn accumulated_len(&self) -> usize {
        self.state.accumulated.len()
    }

    fn finish(self: Box<Self>, stderr: &str) -> StreamFinishResult {
        self.state.finish(stderr)
    }
}

pub struct AntigravityTranscriptParser;

impl AntigravityTranscriptParser {
    fn add_step_usage(json: &serde_json::Value, usage: &mut TokenUsage) {
        let uncached = json_u64(json, &["input_tokens", "inputTokens"]).unwrap_or(0);
        let output = json_u64(json, &["output_tokens", "outputTokens"]).unwrap_or(0);
        let cache_read = json_u64(json, &["cache_read_tokens", "cacheReadTokens"]);
        let total_input = uncached.saturating_add(cache_read.unwrap_or(0));
        if total_input == 0 && output == 0 {
            return;
        }
        usage.input_tokens = usage.input_tokens.saturating_add(total_input);
        usage.output_tokens = usage.output_tokens.saturating_add(output);
        if total_input > 0 {
            usage.last_turn_input_tokens = total_input;
            usage.last_turn_cached_input_tokens = cache_read.unwrap_or(0);
        }
        if let Some(cr) = cache_read {
            usage.cached_input_tokens = usage.cached_input_tokens.saturating_add(cr);
            usage.reports_cache = true;
        }
        usage.call_count = usage.call_count.saturating_add(1);
        if let Some(model) = json_non_empty_str(json, &["model"]) {
            usage.model = Some(model.to_string());
        }
    }
}

impl TranscriptParser for AntigravityTranscriptParser {
    fn parse_token_usage(&self, path: &Path) -> Option<TokenUsage> {
        let file = File::open(path).ok()?;
        let reader = BufReader::new(file);
        let mut usage = TokenUsage::default();
        for line in reader.lines().map_while(Result::ok) {
            if !line.contains("\"PLANNER_RESPONSE\"") {
                continue;
            }
            let Ok(json) = serde_json::from_str::<serde_json::Value>(&line) else {
                continue;
            };
            if json.get("type").and_then(|v| v.as_str()) == Some("PLANNER_RESPONSE") {
                Self::add_step_usage(&json, &mut usage);
            }
        }
        usage.has_data().then_some(usage)
    }

    fn parse_token_usage_turns(&self, path: &Path, fallback_epoch_secs: f64) -> Vec<UsageTurn> {
        let Ok(file) = File::open(path) else {
            return Vec::new();
        };
        let reader = BufReader::new(file);
        let mut turns = Vec::new();
        for line in reader.lines().map_while(Result::ok) {
            if !line.contains("\"PLANNER_RESPONSE\"") {
                continue;
            }
            let Ok(json) = serde_json::from_str::<serde_json::Value>(&line) else {
                continue;
            };
            if json.get("type").and_then(|v| v.as_str()) != Some("PLANNER_RESPONSE") {
                continue;
            }
            let mut step = TokenUsage::default();
            Self::add_step_usage(&json, &mut step);
            if !step.has_data() {
                continue;
            }
            let ts = parse_timestamp_secs(json.get("created_at"))
                .or_else(|| parse_timestamp_secs(json.get("timestamp")))
                .unwrap_or(fallback_epoch_secs);
            turns.push(UsageTurn {
                timestamp_secs: ts,
                model: step.model,
                input_tokens: step.input_tokens,
                output_tokens: step.output_tokens,
                cache_read_tokens: step.cached_input_tokens,
                cache_write_tokens: step.cache_write_tokens,
                call_count: 1,
                reports_cache: step.reports_cache,
            });
        }
        turns
    }

    fn parse_transcript(&self, path: &Path) -> Option<TranscriptDocument> {
        let file = File::open(path).ok()?;
        let reader = BufReader::new(file);
        let mut full_cursor = crate::transcript_paths::AgyFullStepCursor::new(path);
        let mut doc = TranscriptDocument {
            agent_id: "agy".to_string(),
            ..Default::default()
        };
        let mut seq = 0usize;
        let mut turn_index = 0usize;
        let mut active_turn_id: Option<String> = None;
        for line in reader.lines().map_while(Result::ok) {
            let trimmed = line.trim();
            if !trimmed.starts_with('{') {
                continue;
            }
            let Ok(json) = serde_json::from_str::<serde_json::Value>(trimmed) else {
                continue;
            };
            let typ = json.get("type").and_then(|v| v.as_str()).unwrap_or("");
            if doc.session_id.is_none() {
                doc.session_id =
                    json_non_empty_str(&json, &["conversation_id", "session_id"])
                        .map(ToString::to_string);
            }
            if typ == "USER_INPUT" {
                let step_index = json.get("step_index").and_then(|v| v.as_i64());
                let compact_raw =
                    json_non_empty_str(&json, &["text", "content", "prompt"]).unwrap_or("");
                let needs_full = crate::transcript_paths::json_has_truncated_field(
                    &json,
                    &["content", "text", "prompt"],
                ) || crate::transcript_paths::text_contains_truncation_marker(compact_raw);
                let recovered = if needs_full {
                    step_index.and_then(|idx| full_cursor.load_step(idx))
                } else {
                    None
                };
                let effective_json = recovered.as_ref().unwrap_or(&json);
                let raw_text = json_non_empty_str(effective_json, &["text", "content", "prompt"])
                    .unwrap_or(compact_raw);
                let media_items = crate::transcript_signals::extract_agy_turn_media_items(
                    effective_json,
                    raw_text,
                );
                let has_media = !media_items.is_empty();
                let cleaned = crate::prompt_helpers::strip_prompt_wrappers(raw_text);
                if (cleaned.is_empty() && !has_media)
                    || (!cleaned.is_empty() && crate::prompt_helpers::is_internal_user_text(&cleaned))
                {
                    continue;
                }
                let mut attachments: Vec<crate::ir::TranscriptAttachment> = Vec::new();
                for item in media_items {
                    if attachments.len() >= crate::prompt_helpers::MAX_TRANSCRIPT_ATTACHMENTS {
                        break;
                    }
                    let Some(norm_path) =
                        crate::prompt_helpers::normalize_local_file_path(&item.path, None)
                    else {
                        continue;
                    };
                    let mime = item
                        .mime_type
                        .as_deref()
                        .map(|m| m.trim().to_ascii_lowercase());
                    let is_video = mime.as_deref().is_some_and(|m| m.starts_with("video/"))
                        || crate::prompt_helpers::is_video_extension(
                            Path::new(&norm_path)
                                .extension()
                                .and_then(|e| e.to_str())
                                .unwrap_or(""),
                        );
                    if let Some(ref m) = mime
                        && !m.is_empty()
                        && !m.starts_with("image/")
                        && !m.starts_with("video/")
                    {
                        continue;
                    }
                    attachments.push(crate::ir::TranscriptAttachment {
                        ordinal: (attachments.len() + 1) as u32,
                        kind: "file".to_string(),
                        media_kind: if is_video {
                            "video".to_string()
                        } else {
                            "image".to_string()
                        },
                        path: Some(norm_path),
                        mime_type: mime,
                        data_base64: None,
                    });
                }
                turn_index += 1;
                active_turn_id = step_index
                    .map(|idx| format!("agy-step-{idx}"))
                    .or_else(|| Some(format!("agy-turn-{turn_index}")));
                seq += 1;
                doc.messages.push(TranscriptMessage {
                    id: format!("agy-u-{seq}"),
                    role: "user".to_string(),
                    text: cleaned,
                    turn_id: active_turn_id.clone(),
                    timestamp_secs: parse_timestamp_secs(json.get("created_at"))
                        .or_else(|| parse_timestamp_secs(json.get("timestamp"))),
                    attachments,
                });
            } else if typ == "PLANNER_RESPONSE" {
                if doc.model.is_none() {
                    doc.model = json_non_empty_str(&json, &["model"]).map(ToString::to_string);
                }
                if let Some(compact_text) =
                    json_non_empty_str(&json, &["response", "text", "content"])
                {
                    let step_index = json.get("step_index").and_then(|v| v.as_i64());
                    let needs_full = crate::transcript_paths::json_has_truncated_field(
                        &json,
                        &["content", "text", "response"],
                    ) || crate::transcript_paths::text_contains_truncation_marker(compact_text);
                    let recovered = if needs_full {
                        step_index.and_then(|idx| full_cursor.load_step(idx))
                    } else {
                        None
                    };
                    let effective_text = recovered
                        .as_ref()
                        .and_then(|full| {
                            json_non_empty_str(full, &["response", "text", "content"])
                        })
                        .unwrap_or(compact_text);
                    let trimmed_reply = effective_text.trim();
                    if trimmed_reply.is_empty() {
                        continue;
                    }
                    seq += 1;
                    doc.messages.push(TranscriptMessage {
                        id: format!("agy-a-{seq}"),
                        role: "assistant".to_string(),
                        text: trimmed_reply.to_string(),
                        turn_id: active_turn_id.clone(),
                        timestamp_secs: parse_timestamp_secs(json.get("created_at"))
                            .or_else(|| parse_timestamp_secs(json.get("timestamp"))),
                        attachments: Vec::new(),
                    });
                }
            }
        }
        doc.usage = self.parse_token_usage(path);
        Some(doc)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::checklist::{ChecklistStepStatus, reduce_checklist_from_tools};
    use crate::tools::ToolUseRecord;

    #[test]
    fn stream_decoder_parses_real_agy_state_and_tool_info_envelopes() {
        let mut dec = AntigravityStreamDecoder::new();

        // 1. Tool starts with `state: "RUNNING"` and nested `tool_info.parameters`
        let _ = dec.push_line(
            r#"{"event":"step_update","step_update":{"step_index":3,"state":"RUNNING","step_type":"tool","tool_info":{"name":"update_steps","parameters":{"steps":[{"title":"Fix bug","status":"in_progress"},{"title":"Verify","status":"pending"}]}}}}"#,
        );
        // 2. Tool completes with `state: "DONE"` and `tool_info.output`
        let _ = dec.push_line(
            r#"{"event":"step_update","step_update":{"step_index":3,"state":"DONE","step_type":"tool","tool_info":{"name":"update_steps","parameters":{"steps":[{"title":"Fix bug","status":"done"},{"title":"Verify","status":"in_progress"}]},"output":"OK"}}}"#,
        );
        // 3. Tool errors with `state: "ERROR"` and `tool_info.error`
        let _ = dec.push_line(
            r#"{"event":"step_update","step_update":{"step_index":4,"state":"ERROR","step_type":"tool","tool_info":{"name":"run_command","parameters":{"CommandLine":"false"},"error":{"type":"exec","message":"Command exited with 1"}}}}"#,
        );
        // 4. Streaming response text delta
        let _ = dec.push_line(
            r#"{"event":"step_update","step_update":{"step_index":5,"state":"RUNNING","step_type":"agent_response","text_delta":"Fixed!"}}"#,
        );

        let finished = Box::new(dec).finish("");
        assert_eq!(finished.reply, "Fixed!");
        assert_eq!(finished.activities.len(), 2);

        let steps_act = &finished.activities[0];
        assert_eq!(steps_act.name, "update_steps");
        assert_eq!(steps_act.status, "completed");
        assert_eq!(steps_act.output.as_deref(), Some("OK"));

        let err_act = &finished.activities[1];
        assert_eq!(err_act.name, "run_command");
        assert_eq!(err_act.status, "failed");
        assert_eq!(err_act.output.as_deref(), Some("Command exited with 1"));

        // Verify the extracted `tool_info.parameters` feeds cleanly into checklist reduction.
        let records: Vec<ToolUseRecord> = finished
            .activities
            .iter()
            .map(|a| ToolUseRecord {
                id: a.id.clone(),
                name: a.name.clone(),
                input: a.input.clone(),
                output: a.output.clone(),
                status: a.status.clone(),
                turn_id: None,
                timestamp_secs: None,
            })
            .collect();
        let checklist = reduce_checklist_from_tools(&records).expect("expected checklist");
        assert_eq!(checklist.steps.len(), 2);
        assert_eq!(checklist.steps[0].status, ChecklistStepStatus::Completed);
        assert_eq!(checklist.steps[1].status, ChecklistStepStatus::InProgress);
    }

    #[test]
    fn parse_transcript_recovers_truncated_messages_and_preserves_media_only_user_turns() {
        let dir = std::env::temp_dir().join(format!(
            "adeck-agy-trunc-msg-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let compact = dir.join("transcript.jsonl");
        let full = dir.join("transcript_full.jsonl");
        let full_table = "| File | Purpose |\n| --- | --- |\n| `a.md` | Full row 1 |\n| `b.md` | Full row 2 |\n| `c.md` | Full row 3 |";
        let full_prompt = "Please review this very long prompt with complete specifications.";

        std::fs::write(
            &compact,
            concat!(
                r#"{"step_index":0,"type":"USER_INPUT","truncated_fields":["content"],"content":"<USER_REQUEST>\nPlease review <truncated 42 bytes> specifications.\n</USER_REQUEST>"}"#,
                "\n",
                r#"{"step_index":1,"type":"PLANNER_RESPONSE","truncated_fields":["content"],"content":"| File | Purpose |\n| --- | --- |\n| `a.md` | Full row 1 |\n<truncated 1938 bytes>\n| `c.md` | Full row 3 |"}"#,
                "\n",
                r#"{"step_index":2,"type":"USER_INPUT","content":"<USER_REQUEST>\n\n</USER_REQUEST>","media":[{"mime_type":"image/png","uri":"/tmp/shot.png"}]}"#,
                "\n"
            ),
        )
        .unwrap();
        std::fs::write(
            &full,
            format!(
                "{}\n{}\n{}\n",
                serde_json::json!({
                    "step_index": 0,
                    "type": "USER_INPUT",
                    "content": format!("<USER_REQUEST>\n{full_prompt}\n</USER_REQUEST>")
                }),
                serde_json::json!({
                    "step_index": 1,
                    "type": "PLANNER_RESPONSE",
                    "content": full_table
                }),
                serde_json::json!({
                    "step_index": 2,
                    "type": "USER_INPUT",
                    "content": "<USER_REQUEST>\n\n</USER_REQUEST>",
                    "media": [{"mime_type": "image/png", "uri": "/tmp/shot.png"}]
                })
            ),
        )
        .unwrap();

        let doc = AntigravityTranscriptParser
            .parse_transcript(&compact)
            .expect("expected transcript document");
        assert_eq!(doc.messages.len(), 3);
        assert_eq!(doc.messages[0].role, "user");
        assert_eq!(doc.messages[0].text, full_prompt);
        assert_eq!(doc.messages[0].turn_id.as_deref(), Some("agy-step-0"));
        assert_eq!(doc.messages[1].role, "assistant");
        assert_eq!(doc.messages[1].text, full_table);
        assert!(!doc.messages[1].text.contains("<truncated"));
        assert_eq!(doc.messages[2].role, "user");
        assert_eq!(doc.messages[2].text, "");
        assert_eq!(doc.messages[2].turn_id.as_deref(), Some("agy-step-2"));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn result_usage_exceeding_context_window_does_not_masquerade_as_last_turn_context() {
        let mut dec = AntigravityStreamDecoder::new();
        let _ = dec.push_line(
            r#"{"event":"result","result":{"conversation_id":"agy-huge","status":"SUCCESS","response":"Done.","usage":{"input_tokens":1445674,"cache_read_tokens":74071354,"output_tokens":425118,"context_window":1000000}}}"#,
        );
        let finished = Box::new(dec).finish("");
        let usage = finished.usage.expect("expected usage");
        assert_eq!(usage.input_tokens, 75_517_028);
        assert_eq!(usage.context_window, Some(1_000_000));
        assert_eq!(
            usage.last_turn_input_tokens, 0,
            "cumulative multi-step result totals larger than context_window must not populate last_turn_input_tokens"
        );
    }
}
