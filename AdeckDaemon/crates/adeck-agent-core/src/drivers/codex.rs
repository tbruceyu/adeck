use std::collections::HashMap;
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

pub struct CodexDriver {
    descriptor: AgentDescriptor,
    transcript_parser: CodexTranscriptParser,
}

impl CodexDriver {
    pub fn new(descriptor: AgentDescriptor) -> Self {
        Self {
            descriptor,
            transcript_parser: CodexTranscriptParser::new("codex"),
        }
    }
}

impl AgentDriver for CodexDriver {
    fn id(&self) -> &str {
        &self.descriptor.id
    }

    fn descriptor(&self) -> &AgentDescriptor {
        &self.descriptor
    }

    fn create_stream_decoder(&self) -> Box<dyn StreamDecoder> {
        Box::new(CodexStreamDecoder::new("codex"))
    }

    fn transcript_parser(&self) -> Option<&dyn TranscriptParser> {
        Some(&self.transcript_parser)
    }
}

pub struct CodexStreamDecoder {
    state: StreamState,
    item_texts: HashMap<String, String>,
}

impl CodexStreamDecoder {
    pub fn new(driver_name: &'static str) -> Self {
        Self {
            state: StreamState::new(driver_name),
            item_texts: HashMap::new(),
        }
    }

    fn consume_json(&mut self, val: &serde_json::Value) -> Vec<CanonicalEvent> {
        let mut out = Vec::new();
        self.state.capture_session_id(
            val.get("thread_id")
                .or_else(|| val.get("session_id"))
                .and_then(|v| v.as_str()),
            &mut out,
        );
        let typ = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
        match typ {
            "thread.started" | "turn.started" | "session_meta" => {
                if let Some(m) = json_non_empty_str(val, &["model"]) {
                    self.state.usage.model = Some(m.to_string());
                }
            }
            "item.agent_message.delta" => {
                if let Some(delta) = val.get("delta").and_then(|v| v.as_str())
                    && !delta.is_empty()
                {
                    let item_id = val
                        .get("item_id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("default")
                        .to_string();
                    let is_new_item = self
                        .item_texts
                        .get(&item_id)
                        .is_none_or(|s| s.is_empty());
                    if is_new_item && !self.state.accumulated.trim().is_empty() {
                        self.state.append_delta("\n\n", &mut out);
                    }
                    self.item_texts.entry(item_id).or_default().push_str(delta);
                    self.state.append_delta(delta, &mut out);
                }
            }
            "item.started" | "item.updated" | "item.completed" => {
                let is_completed = typ == "item.completed";
                if let Some(item) = val.get("item") {
                    let itype = item.get("type").and_then(|v| v.as_str()).unwrap_or("");
                    let item_id = item
                        .get("id")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .map(ToString::to_string)
                        .unwrap_or_else(|| self.state.next_activity_id("codex"));
                    match itype {
                        "agent_message" if typ != "item.started" => {
                            if let Some(text) = item.get("text").and_then(|v| v.as_str())
                                && !text.is_empty()
                            {
                                if let Some(prev) = self.item_texts.get(&item_id) {
                                    if text.len() > prev.len() && text.starts_with(prev.as_str()) {
                                        let suffix = &text[prev.len()..];
                                        self.item_texts.insert(item_id, text.to_string());
                                        self.state.append_delta(suffix, &mut out);
                                    }
                                } else {
                                    self.item_texts.insert(item_id, text.to_string());
                                    if !self.state.accumulated.trim().is_empty() {
                                        self.state.append_delta("\n\n", &mut out);
                                    }
                                    self.state.append_delta(text, &mut out);
                                }
                            }
                        }
                        "agent_message" => {}
                        "command_execution" => {
                            let cmd = item
                                .get("command")
                                .and_then(|v| v.as_str())
                                .map(|c| serde_json::json!({ "command": c }).to_string());
                            let output = item
                                .get("aggregated_output")
                                .and_then(|v| v.as_str())
                                .filter(|s| !s.is_empty())
                                .map(ToString::to_string);
                            let exit_code = item.get("exit_code").and_then(|v| v.as_i64());
                            let status = if is_completed {
                                if exit_code.is_some_and(|c| c != 0) {
                                    "failed"
                                } else {
                                    "completed"
                                }
                            } else {
                                "running"
                            };
                            self.state.upsert_activity(
                                item_id,
                                Some("Bash"),
                                cmd,
                                output,
                                status,
                                &mut out,
                            );
                            if !is_completed {
                                self.state
                                    .emit_status("Running command…".to_string(), &mut out);
                            }
                        }
                        "mcp_tool_call" => {
                            let tool = item
                                .get("tool")
                                .and_then(|v| v.as_str())
                                .unwrap_or("tool");
                            let args = item
                                .get("arguments")
                                .map(|v| json_value_to_compact_string(v, MAX_ACTIVITY_INPUT_CHARS));
                            let output = item
                                .get("result")
                                .or_else(|| item.get("error"))
                                .map(|v| {
                                    json_value_to_compact_string(v, MAX_ACTIVITY_OUTPUT_CHARS)
                                });
                            let has_err = item.get("error").is_some_and(|v| !v.is_null());
                            let status = if is_completed {
                                if has_err { "failed" } else { "completed" }
                            } else {
                                "running"
                            };
                            self.state.upsert_activity(
                                item_id,
                                Some(tool),
                                args,
                                output,
                                status,
                                &mut out,
                            );
                            if !is_completed {
                                self.state.emit_status(format!("Running {tool}…"), &mut out);
                            }
                        }
                        "file_change" => {
                            let changes = item
                                .get("changes")
                                .map(|v| json_value_to_compact_string(v, MAX_ACTIVITY_INPUT_CHARS));
                            let raw_status =
                                item.get("status").and_then(|v| v.as_str()).unwrap_or("");
                            let status = if is_completed {
                                if raw_status.eq_ignore_ascii_case("failed") {
                                    "failed"
                                } else {
                                    "completed"
                                }
                            } else {
                                "running"
                            };
                            self.state.upsert_activity(
                                item_id,
                                Some("Edit"),
                                changes,
                                None,
                                status,
                                &mut out,
                            );
                            if !is_completed {
                                self.state.emit_status("Editing files…".to_string(), &mut out);
                            }
                        }
                        "collab_tool_call" => {
                            let tool = json_non_empty_str(item, &["tool", "name"])
                                .unwrap_or("Subagent");
                            let desc = json_non_empty_str(item, &["prompt", "description"])
                                .map(ToString::to_string);
                            let status = if is_completed { "completed" } else { "running" };
                            self.state.emit_subagent(
                                SubagentEvent {
                                    id: item_id.clone(),
                                    name: Some(tool.to_string()),
                                    description: desc.clone(),
                                    status: status.to_string(),
                                },
                                &mut out,
                            );
                            self.state.upsert_activity(
                                item_id,
                                Some(tool),
                                desc,
                                None,
                                status,
                                &mut out,
                            );
                        }
                        "todo_list" => {
                            if let Some(items) = item.get("items").and_then(|v| v.as_array()) {
                                let payload = serde_json::json!({ "items": items }).to_string();
                                self.state.upsert_activity(
                                    item_id,
                                    Some("update_plan"),
                                    Some(payload),
                                    None,
                                    if is_completed { "completed" } else { "running" },
                                    &mut out,
                                );
                            }
                        }
                        "reasoning" => {
                            let text = item
                                .get("text")
                                .and_then(|v| v.as_str())
                                .map(ToString::to_string);
                            self.state.upsert_thinking(
                                item_id,
                                text,
                                if is_completed { "completed" } else { "running" },
                                &mut out,
                            );
                            if !is_completed {
                                self.state.emit_status("Thinking…".to_string(), &mut out);
                            }
                        }
                        other if !other.is_empty() => {
                            self.state
                                .unknown_events
                                .record(&format!("{typ}:{other}"));
                        }
                        _ => {}
                    }
                }
            }
            "turn.completed" => {
                if let Some(raw) = val.get("usage") {
                    let prev = self.state.usage.clone();
                    let input = json_u64(raw, &["input_tokens", "prompt_tokens"]).unwrap_or(0);
                    let output = json_u64(raw, &["output_tokens", "completion_tokens"]).unwrap_or(0);
                    let cached = json_u64(raw, &["cached_input_tokens", "cached_tokens"]);
                    if input > 0 || output > 0 {
                        self.state.usage.input_tokens =
                            self.state.usage.input_tokens.saturating_add(input);
                        self.state.usage.output_tokens =
                            self.state.usage.output_tokens.saturating_add(output);
                        self.state.usage.call_count = self.state.usage.call_count.saturating_add(1);
                        if input > 0 {
                            self.state.usage.last_turn_input_tokens = input;
                            self.state.usage.last_turn_cached_input_tokens = cached.unwrap_or(0);
                        }
                        if let Some(c) = cached {
                            self.state.usage.cached_input_tokens =
                                self.state.usage.cached_input_tokens.saturating_add(c);
                            self.state.usage.reports_cache = true;
                        }
                        if let Some(m) = val.get("model").and_then(|v| v.as_str()) {
                            self.state.usage.model = Some(m.to_string());
                        }
                        self.state.emit_usage_if_changed(&prev, &mut out);
                    }
                }
            }
            "turn.failed" | "error" => {
                if let Some(err) = val
                    .get("error")
                    .and_then(|e| e.get("message").or(Some(e)))
                    .or_else(|| val.get("message"))
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
                {
                    self.state.emit_error(err.to_string(), &mut out);
                }
            }
            "" => {}
            other => {
                self.state.unknown_events.record(other);
            }
        }
        out
    }
}

impl StreamDecoder for CodexStreamDecoder {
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

pub struct CodexTranscriptParser {
    agent_id: &'static str,
}

impl CodexTranscriptParser {
    pub fn new(agent_id: &'static str) -> Self {
        Self { agent_id }
    }

    fn replace_openai_usage(raw: &serde_json::Value, model: Option<&str>, usage: &mut TokenUsage) {
        let input = json_u64(raw, &["input_tokens", "inputTokens", "prompt_tokens"]).unwrap_or(0);
        let output =
            json_u64(raw, &["output_tokens", "outputTokens", "completion_tokens"]).unwrap_or(0);
        let reasoning = json_u64(raw, &["reasoning_output_tokens"]).unwrap_or(0);
        let cached = json_u64(
            raw,
            &["cached_input_tokens", "cachedInputTokens", "cached_tokens"],
        );
        let cache_write =
            json_u64(raw, &["cache_write_input_tokens", "cacheWriteInputTokens"]).unwrap_or(0);
        if input == 0 && output == 0 && reasoning == 0 && cached.is_none() {
            return;
        }
        usage.input_tokens = input;
        usage.output_tokens = output.saturating_add(reasoning);
        usage.reasoning_tokens = reasoning;
        usage.cache_write_tokens = cache_write;
        if let Some(c) = cached {
            usage.cached_input_tokens = c;
            usage.reports_cache = true;
        }
        usage.call_count = usage.call_count.max(1);
        if let Some(m) = model.map(str::trim).filter(|s| !s.is_empty()) {
            usage.model = Some(m.to_string());
        }
    }

    pub fn parse_codex_usage(path: &Path) -> Option<TokenUsage> {
        let file = File::open(path).ok()?;
        let reader = BufReader::new(file);
        let mut usage = TokenUsage::default();
        let mut context_model: Option<String> = None;

        for line in reader.lines().map_while(Result::ok) {
            if !line.contains("\"token_count\"")
                && !line.contains("\"token_usage\"")
                && !line.contains("\"turn_context\"")
                && !line.contains("\"session_meta\"")
            {
                continue;
            }
            let Ok(json) = serde_json::from_str::<serde_json::Value>(&line) else {
                continue;
            };
            let top_type = json.get("type").and_then(|v| v.as_str());
            let payload = json.get("payload").unwrap_or(&json);
            if top_type == Some("turn_context") || top_type == Some("session_meta") {
                if let Some(m) = json_non_empty_str(payload, &["model"]) {
                    context_model = Some(m.to_string());
                }
                continue;
            }
            let typ = payload.get("type").and_then(|v| v.as_str()).or(top_type);
            if typ != Some("token_count") && typ != Some("token_usage") {
                continue;
            }
            let info = payload.get("info").unwrap_or(payload);
            if let Some(cw) = json_u64(info, &["model_context_window", "context_window"])
                && cw > 0
            {
                usage.context_window = Some(cw);
            }
            let total = info
                .get("total_token_usage")
                .or_else(|| info.get("total"))
                .unwrap_or(info);
            let model = json_non_empty_str(info, &["model"])
                .or_else(|| json_non_empty_str(payload, &["model"]))
                .map(ToString::to_string)
                .or_else(|| context_model.clone());
            Self::replace_openai_usage(total, model.as_deref(), &mut usage);
            if let Some(last) = info.get("last_token_usage").or_else(|| info.get("last")) {
                let last_in =
                    json_u64(last, &["input_tokens", "inputTokens", "prompt_tokens"]).unwrap_or(0);
                if last_in > 0 {
                    usage.last_turn_input_tokens = last_in;
                    if let Some(last_cached) = json_u64(
                        last,
                        &["cached_input_tokens", "cachedInputTokens", "cached_tokens"],
                    ) {
                        usage.last_turn_cached_input_tokens = last_cached;
                        usage.reports_cache = true;
                    }
                }
            }
        }
        usage.has_data().then_some(usage)
    }

    pub fn parse_codex_turns(path: &Path, fallback_epoch_secs: f64) -> Vec<UsageTurn> {
        let Ok(file) = File::open(path) else {
            return Vec::new();
        };
        let reader = BufReader::new(file);
        let mut turns = Vec::new();
        let mut context_model: Option<String> = None;
        let mut prev_in = 0u64;
        let mut prev_out = 0u64;
        let mut prev_cr = 0u64;
        let mut prev_cw = 0u64;

        for line in reader.lines().map_while(Result::ok) {
            if !line.contains("\"token_count\"")
                && !line.contains("\"token_usage\"")
                && !line.contains("\"turn_context\"")
                && !line.contains("\"session_meta\"")
            {
                continue;
            }
            let Ok(json) = serde_json::from_str::<serde_json::Value>(&line) else {
                continue;
            };
            let top_type = json.get("type").and_then(|v| v.as_str());
            let payload = json.get("payload").unwrap_or(&json);
            if top_type == Some("turn_context") || top_type == Some("session_meta") {
                if let Some(m) = json_non_empty_str(payload, &["model"]) {
                    context_model = Some(m.to_string());
                }
                continue;
            }
            let typ = payload.get("type").and_then(|v| v.as_str()).or(top_type);
            if typ != Some("token_count") && typ != Some("token_usage") {
                continue;
            }
            let info = payload.get("info").unwrap_or(payload);
            let total = info
                .get("total_token_usage")
                .or_else(|| info.get("total"))
                .unwrap_or(info);
            let cur_in =
                json_u64(total, &["input_tokens", "inputTokens", "prompt_tokens"]).unwrap_or(0);
            let cur_out = json_u64(total, &["output_tokens", "outputTokens", "completion_tokens"])
                .unwrap_or(0)
                .saturating_add(json_u64(total, &["reasoning_output_tokens"]).unwrap_or(0));
            let cur_cr = json_u64(
                total,
                &["cached_input_tokens", "cachedInputTokens", "cached_tokens"],
            );
            let cur_cw =
                json_u64(total, &["cache_write_input_tokens", "cacheWriteInputTokens"]).unwrap_or(0);
            let cur_cr_val = cur_cr.unwrap_or(0);

            let delta_in = if cur_in >= prev_in {
                cur_in - prev_in
            } else {
                cur_in
            };
            let delta_out = if cur_out >= prev_out {
                cur_out - prev_out
            } else {
                cur_out
            };
            let delta_cr = if cur_cr_val >= prev_cr {
                cur_cr_val - prev_cr
            } else {
                cur_cr_val
            };
            let delta_cw = if cur_cw >= prev_cw {
                cur_cw - prev_cw
            } else {
                cur_cw
            };
            if delta_in == 0 && delta_out == 0 {
                continue;
            }
            prev_in = cur_in;
            prev_out = cur_out;
            prev_cr = cur_cr_val;
            prev_cw = cur_cw;

            let model = json_non_empty_str(info, &["model"])
                .or_else(|| json_non_empty_str(payload, &["model"]))
                .map(ToString::to_string)
                .or_else(|| context_model.clone());
            let ts = parse_timestamp_secs(json.get("timestamp")).unwrap_or(fallback_epoch_secs);
            turns.push(UsageTurn {
                timestamp_secs: ts,
                model,
                input_tokens: delta_in,
                output_tokens: delta_out,
                cache_read_tokens: delta_cr,
                cache_write_tokens: delta_cw,
                call_count: 1,
                reports_cache: cur_cr.is_some(),
            });
        }
        turns
    }

    pub fn parse_codex_transcript(agent_id: &str, path: &Path) -> Option<TranscriptDocument> {
        let file = File::open(path).ok()?;
        let reader = BufReader::new(file);
        let mut doc = TranscriptDocument {
            agent_id: agent_id.to_string(),
            ..Default::default()
        };
        let mut seq = 0usize;
        let mut active_turn_id: Option<String> = None;

        for line in reader.lines().map_while(Result::ok) {
            let trimmed = line.trim();
            if !trimmed.starts_with('{') {
                continue;
            }
            let Ok(json) = serde_json::from_str::<serde_json::Value>(trimmed) else {
                continue;
            };
            let top_type = json.get("type").and_then(|v| v.as_str()).unwrap_or("");
            let payload = json.get("payload").unwrap_or(&json);
            if top_type == "session_meta" {
                if doc.session_id.is_none() {
                    doc.session_id =
                        json_non_empty_str(payload, &["id", "thread_id"]).map(ToString::to_string);
                }
                if doc.model.is_none() {
                    doc.model = json_non_empty_str(payload, &["model"]).map(ToString::to_string);
                }
            } else if top_type == "turn_context" {
                if let Some(tid) = json_non_empty_str(payload, &["turn_id"]) {
                    active_turn_id = Some(tid.to_string());
                }
            } else if top_type == "event_msg" {
                let ptype = payload.get("type").and_then(|v| v.as_str()).unwrap_or("");
                if ptype == "task_started"
                    && let Some(tid) = json_non_empty_str(payload, &["turn_id"])
                {
                    active_turn_id = Some(tid.to_string());
                } else if ptype == "user_message"
                    && let Some(msg) = json_non_empty_str(payload, &["message"])
                {
                    let cleaned = crate::prompt_helpers::strip_prompt_wrappers(msg);
                    if cleaned.is_empty() || crate::prompt_helpers::is_internal_user_text(&cleaned)
                    {
                        continue;
                    }
                    seq += 1;
                    doc.messages.push(TranscriptMessage {
                        id: format!("{agent_id}-u-{seq}"),
                        role: "user".to_string(),
                        text: cleaned,
                        turn_id: active_turn_id.clone(),
                        timestamp_secs: parse_timestamp_secs(json.get("timestamp")),
                    });
                } else if ptype == "agent_message"
                    && let Some(msg) = json_non_empty_str(payload, &["message", "text"])
                {
                    seq += 1;
                    doc.messages.push(TranscriptMessage {
                        id: format!("{agent_id}-a-{seq}"),
                        role: "assistant".to_string(),
                        text: msg.trim().to_string(),
                        turn_id: active_turn_id.clone(),
                        timestamp_secs: parse_timestamp_secs(json.get("timestamp")),
                    });
                }
            }
        }
        doc.usage = Self::parse_codex_usage(path);
        Some(doc)
    }
}

impl TranscriptParser for CodexTranscriptParser {
    fn parse_token_usage(&self, path: &Path) -> Option<TokenUsage> {
        Self::parse_codex_usage(path)
    }

    fn parse_token_usage_turns(&self, path: &Path, fallback_epoch_secs: f64) -> Vec<UsageTurn> {
        Self::parse_codex_turns(path, fallback_epoch_secs)
    }

    fn parse_transcript(&self, path: &Path) -> Option<TranscriptDocument> {
        Self::parse_codex_transcript(self.agent_id, path)
    }
}
