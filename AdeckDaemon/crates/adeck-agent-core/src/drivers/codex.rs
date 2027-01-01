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

        struct CodexTimingDraft {
            started_at_secs: Option<f64>,
            ended_at_secs: Option<f64>,
            duration_secs: Option<f64>,
        }

        let mut mutation_messages: Vec<TranscriptMessage> = Vec::new();
        let mut legacy_messages: Vec<TranscriptMessage> = Vec::new();
        let mut item_messages: Vec<TranscriptMessage> = Vec::new();
        let mut response_messages: Vec<TranscriptMessage> = Vec::new();
        let mut timing_order: Vec<String> = Vec::new();
        let mut timing_by_turn: HashMap<String, CodexTimingDraft> = HashMap::new();
        let mut active_turn_id: Option<String> = None;
        let mut session_cwd: Option<String> = None;
        let mut cwd_by_turn: HashMap<String, String> = HashMap::new();
        let mut seq = 0usize;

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
            let ts = parse_timestamp_secs(json.get("timestamp"));

            match top_type {
                "session_meta" => {
                    if doc.session_id.is_none() {
                        doc.session_id = json_non_empty_str(payload, &["id", "thread_id"])
                            .map(ToString::to_string);
                    }
                    if doc.model.is_none() {
                        doc.model =
                            json_non_empty_str(payload, &["model"]).map(ToString::to_string);
                    }
                    if let Some(cwd) = json_non_empty_str(payload, &["cwd"])
                        .or_else(|| json_non_empty_str(&json, &["cwd"]))
                    {
                        session_cwd = Some(cwd.to_string());
                    }
                }
                "turn_context" => {
                    if let Some(tid) = json_non_empty_str(payload, &["turn_id"]) {
                        active_turn_id = Some(tid.to_string());
                        if let Some(cwd) = json_non_empty_str(payload, &["cwd"]) {
                            cwd_by_turn.insert(tid.to_string(), cwd.to_string());
                        }
                    }
                }
                "history_mutation" => {
                    if payload.get("operation").and_then(|v| v.as_str()) == Some("append")
                        && let Some(items) = payload.get("items").and_then(|v| v.as_array())
                    {
                        let turn_id = json_non_empty_str(payload, &["turn_id"])
                            .map(ToString::to_string);
                        let cwd = turn_id
                            .as_deref()
                            .and_then(|t| cwd_by_turn.get(t))
                            .or(session_cwd.as_ref())
                            .map(String::as_str);
                        for item in items {
                            if item.get("type").and_then(|v| v.as_str()) != Some("message") {
                                continue;
                            }
                            let role = item.get("role").and_then(|v| v.as_str()).unwrap_or("");
                            if role != "user" && role != "assistant" {
                                continue;
                            }
                            if let Some((text, attachments)) =
                                codex_content_message(item, role == "user", cwd)
                            {
                                seq += 1;
                                mutation_messages.push(TranscriptMessage {
                                    id: format!("{agent_id}-m-{seq}"),
                                    role: role.to_string(),
                                    text,
                                    turn_id: turn_id.clone(),
                                    timestamp_secs: ts,
                                    attachments,
                                });
                            }
                        }
                    }
                }
                "response_item" => {
                    if payload.get("type").and_then(|v| v.as_str()) == Some("message") {
                        let role = payload.get("role").and_then(|v| v.as_str()).unwrap_or("");
                        if role == "user" || role == "assistant" {
                            let meta = payload.get("internal_chat_message_metadata_passthrough");
                            let turn_id = meta
                                .and_then(|m| json_non_empty_str(m, &["turn_id"]))
                                .map(ToString::to_string)
                                .or_else(|| active_turn_id.clone());
                            let cwd = turn_id
                                .as_deref()
                                .and_then(|t| cwd_by_turn.get(t))
                                .or(session_cwd.as_ref())
                                .map(String::as_str);
                            if let Some((text, attachments)) =
                                codex_content_message(payload, role == "user", cwd)
                            {
                                let skip = if role == "user" {
                                    if let Some(kinds) = meta
                                        .and_then(|m| m.get("content_item_kinds"))
                                        .and_then(|v| v.as_array())
                                    {
                                        !kinds.iter().any(|k| {
                                            matches!(
                                                k.as_str(),
                                                Some("user.text") | Some("user.image")
                                            )
                                        })
                                    } else {
                                        attachments.is_empty() && is_codex_injected_context(&text)
                                    }
                                } else {
                                    false
                                };
                                if !skip {
                                    seq += 1;
                                    response_messages.push(TranscriptMessage {
                                        id: format!("{agent_id}-r-{seq}"),
                                        role: role.to_string(),
                                        text,
                                        turn_id,
                                        timestamp_secs: ts,
                                        attachments,
                                    });
                                }
                            }
                        }
                    }
                }
                "event_msg" => {
                    let ptype = payload.get("type").and_then(|v| v.as_str()).unwrap_or("");
                    if matches!(
                        ptype,
                        "task_started" | "task_complete" | "turn_aborted" | "turn_failed"
                    ) {
                        if ptype == "task_started"
                            && let Some(tid) = json_non_empty_str(payload, &["turn_id"])
                        {
                            active_turn_id = Some(tid.to_string());
                        }
                        if let Some(tid) = json_non_empty_str(payload, &["turn_id", "root_turn_id"])
                            .map(ToString::to_string)
                            .or_else(|| active_turn_id.clone())
                        {
                            let entry = timing_by_turn.entry(tid.clone()).or_insert_with(|| {
                                timing_order.push(tid);
                                CodexTimingDraft {
                                    started_at_secs: None,
                                    ended_at_secs: None,
                                    duration_secs: None,
                                }
                            });
                            let payload_start =
                                parse_codex_unix_timestamp(payload.get("started_at"));
                            if ptype == "task_started" {
                                entry.started_at_secs =
                                    ts.or(payload_start).or(entry.started_at_secs);
                            } else {
                                entry.started_at_secs = entry.started_at_secs.or(payload_start);
                                entry.ended_at_secs = ts
                                    .or_else(|| {
                                        parse_codex_unix_timestamp(payload.get("completed_at"))
                                    })
                                    .or(entry.ended_at_secs);
                                if let Some(ms) = parse_f64_value(payload.get("duration_ms"))
                                    && (0.0..=(365.0 * 24.0 * 3600.0 * 1000.0)).contains(&ms)
                                {
                                    entry.duration_secs = Some(ms / 1000.0);
                                }
                            }
                        }
                    }

                    let payload_turn_id = json_non_empty_str(payload, &["turn_id"])
                        .map(ToString::to_string)
                        .or_else(|| active_turn_id.clone());
                    let payload_cwd = payload_turn_id
                        .as_deref()
                        .and_then(|t| cwd_by_turn.get(t))
                        .or(session_cwd.as_ref())
                        .map(String::as_str);

                    if ptype == "item_completed"
                        && let Some(item) = payload.get("item")
                    {
                        let role = match item.get("type").and_then(|v| v.as_str()) {
                            Some("UserMessage") => Some("user"),
                            Some("AgentMessage") => Some("assistant"),
                            _ => None,
                        };
                        if let Some(role) = role
                            && let Some((text, attachments)) =
                                codex_content_message(item, role == "user", payload_cwd)
                        {
                            seq += 1;
                            item_messages.push(TranscriptMessage {
                                id: format!("{agent_id}-i-{seq}"),
                                role: role.to_string(),
                                text,
                                turn_id: payload_turn_id,
                                timestamp_secs: ts,
                                attachments,
                            });
                            continue;
                        }
                    }

                    if ptype == "user_message" {
                        let raw_msg = payload
                            .get("message")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .trim();
                        let cleaned = crate::prompt_helpers::strip_prompt_wrappers(raw_msg);
                        let attachments = codex_legacy_attachments(payload, payload_cwd);
                        if (cleaned.is_empty() && attachments.is_empty())
                            || (!cleaned.is_empty()
                                && crate::prompt_helpers::is_internal_user_text(&cleaned)
                                && attachments.is_empty())
                        {
                            continue;
                        }
                        seq += 1;
                        legacy_messages.push(TranscriptMessage {
                            id: format!("{agent_id}-u-{seq}"),
                            role: "user".to_string(),
                            text: cleaned,
                            turn_id: payload_turn_id,
                            timestamp_secs: ts,
                            attachments,
                        });
                    } else if ptype == "agent_message"
                        && let Some(msg) = json_non_empty_str(payload, &["message", "text"])
                    {
                        seq += 1;
                        legacy_messages.push(TranscriptMessage {
                            id: format!("{agent_id}-a-{seq}"),
                            role: "assistant".to_string(),
                            text: msg.trim().to_string(),
                            turn_id: active_turn_id.clone(),
                            timestamp_secs: ts,
                            attachments: Vec::new(),
                        });
                    }
                }
                _ => {}
            }
        }

        let sources = [
            mutation_messages,
            legacy_messages,
            item_messages,
            response_messages,
        ];
        let winning_idx = sources
            .iter()
            .position(|s| s.iter().any(|m| m.role == "user"))
            .or_else(|| sources.iter().position(|s| !s.is_empty()));

        if let Some(idx) = winning_idx {
            let mut selected = sources[idx].clone();
            let alternates = &sources[(idx + 1)..];
            enrich_codex_attachments(&mut selected, alternates);
            doc.messages = selected;
        }

        for tid in timing_order {
            if let Some(t) = timing_by_turn.remove(&tid) {
                let duration_secs = t.duration_secs.or_else(|| {
                    match (t.started_at_secs, t.ended_at_secs) {
                        (Some(s), Some(e)) => Some((e - s).max(0.0)),
                        _ => None,
                    }
                });
                doc.turn_timings.push(crate::ir::TurnTiming {
                    turn_id: tid,
                    started_at_secs: t.started_at_secs,
                    ended_at_secs: t.ended_at_secs,
                    duration_secs,
                });
            }
        }

        doc.usage = Self::parse_codex_usage(path);
        Some(doc)
    }
}

fn is_codex_injected_context(text: &str) -> bool {
    text.starts_with('<') || text.starts_with("# AGENTS.md instructions")
}

fn parse_f64_value(val: Option<&serde_json::Value>) -> Option<f64> {
    let val = val?;
    let n = val
        .as_f64()
        .or_else(|| val.as_str().and_then(|s| s.trim().parse::<f64>().ok()))?;
    n.is_finite().then_some(n)
}

fn parse_codex_unix_timestamp(val: Option<&serde_json::Value>) -> Option<f64> {
    let raw = parse_f64_value(val)?;
    if raw <= 0.0 {
        return None;
    }
    if raw > 1_000_000_000_000.0 {
        Some(raw / 1000.0)
    } else {
        Some(raw)
    }
}

fn codex_block_text<'a>(block: &'a serde_json::Value) -> Option<&'a str> {
    let typ = block
        .get("type")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if typ == "text" || typ == "input_text" || typ == "output_text" {
        block.get("text").and_then(|v| v.as_str())
    } else {
        None
    }
}

fn codex_canonical_image_frame(text: &str) -> Option<(u32, &str)> {
    let trimmed = text.trim();
    let prefix = "<image name=[Image #";
    let sep = "] path=\"";
    let suffix = "\">";
    if !trimmed.starts_with(prefix) || !trimmed.ends_with(suffix) {
        return None;
    }
    let rest = &trimmed[prefix.len()..trimmed.len() - suffix.len()];
    let (ord_str, path) = rest.split_once(sep)?;
    let ordinal = ord_str.parse::<u32>().ok().filter(|&n| n > 0)?;
    if path.is_empty() {
        return None;
    }
    Some((ordinal, path))
}

fn codex_content_message(
    container: &serde_json::Value,
    is_user: bool,
    cwd: Option<&str>,
) -> Option<(String, Vec<crate::ir::TranscriptAttachment>)> {
    let mut parts: Vec<String> = Vec::new();
    let mut attachments: Vec<crate::ir::TranscriptAttachment> = Vec::new();
    let mut image_ordinal = 0u32;

    if let Some(blocks) = container.get("content").and_then(|v| v.as_array()) {
        let mut idx = 0usize;
        while idx < blocks.len() {
            let block = &blocks[idx];
            let typ = block
                .get("type")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            if is_user
                && idx + 2 < blocks.len()
                && let Some(opener) = codex_block_text(block)
                && let Some((ordinal, raw_path)) = codex_canonical_image_frame(opener)
                && blocks[idx + 1]
                    .get("type")
                    .and_then(|v| v.as_str())
                    .is_some_and(|t| t.eq_ignore_ascii_case("input_image"))
                && codex_block_text(&blocks[idx + 2]).is_some_and(|t| t.trim() == "</image>")
            {
                image_ordinal = (image_ordinal + 1).max(ordinal);
                parts.push(format!("[Image #{ordinal}]"));
                if attachments.len() < crate::prompt_helpers::MAX_TRANSCRIPT_ATTACHMENTS
                    && let Some(norm) =
                        crate::prompt_helpers::normalize_local_file_path(raw_path, cwd)
                {
                    attachments.push(crate::ir::TranscriptAttachment {
                        ordinal,
                        kind: "file".to_string(),
                        media_kind: crate::prompt_helpers::infer_media_kind(&norm, None)
                            .to_string(),
                        path: Some(norm),
                        mime_type: None,
                        data_base64: None,
                    });
                }
                idx += 3;
                continue;
            }

            if let Some(raw) = codex_block_text(block) {
                let t = raw.trim();
                if !t.is_empty() {
                    parts.push(t.to_string());
                }
            } else if is_user
                && matches!(
                    typ.as_str(),
                    "local_image"
                        | "local_video"
                        | "input_video"
                        | "video"
                        | "local_file"
                        | "input_file"
                )
            {
                if let Some(raw_path) =
                    json_non_empty_str(block, &["path", "file_path", "uri", "url"])
                    && let Some(norm) =
                        crate::prompt_helpers::normalize_local_file_path(raw_path, cwd)
                {
                    let mime = json_non_empty_str(block, &["mime_type", "mimeType"])
                        .map(|m| m.to_ascii_lowercase());
                    let ext = Path::new(&norm)
                        .extension()
                        .and_then(|e| e.to_str())
                        .unwrap_or("");
                    let is_video = typ.contains("video")
                        || mime.as_deref().is_some_and(|m| m.starts_with("video/"))
                        || crate::prompt_helpers::is_video_extension(ext);
                    let is_image = typ == "local_image"
                        || mime.as_deref().is_some_and(|m| m.starts_with("image/"))
                        || (!is_video && crate::prompt_helpers::is_image_extension(ext));
                    if is_video || is_image {
                        image_ordinal += 1;
                        if attachments.len() < crate::prompt_helpers::MAX_TRANSCRIPT_ATTACHMENTS {
                            attachments.push(crate::ir::TranscriptAttachment {
                                ordinal: image_ordinal,
                                kind: "file".to_string(),
                                media_kind: if is_video {
                                    "video".to_string()
                                } else {
                                    "image".to_string()
                                },
                                path: Some(norm),
                                mime_type: mime,
                                data_base64: None,
                            });
                        }
                    }
                }
            } else if is_user && (typ == "image" || typ == "input_image") {
                image_ordinal += 1;
            }
            idx += 1;
        }
    } else if let Some(raw) = container.get("content").and_then(|v| v.as_str()) {
        let t = raw.trim();
        if !t.is_empty() {
            parts.push(t.to_string());
        }
    } else if let Some(raw) = container.get("text").and_then(|v| v.as_str()) {
        let t = raw.trim();
        if !t.is_empty() {
            parts.push(t.to_string());
        }
    }

    let joined = parts.join("\n");
    if joined.is_empty() && attachments.is_empty() {
        None
    } else {
        Some((joined, attachments))
    }
}

fn codex_legacy_attachments(
    payload: &serde_json::Value,
    cwd: Option<&str>,
) -> Vec<crate::ir::TranscriptAttachment> {
    let remote_images = payload
        .get("images")
        .and_then(|v| v.as_array())
        .map_or(0, Vec::len);
    let file_ids = payload
        .get("file_ids")
        .and_then(|v| v.as_array())
        .map_or(0, Vec::len);
    if remote_images > 0 || file_ids > 0 {
        return Vec::new();
    }
    let mut combined: Vec<(&str, bool)> = Vec::new();
    if let Some(arr) = payload.get("local_images").and_then(|v| v.as_array()) {
        for item in arr.iter().filter_map(|v| v.as_str()) {
            combined.push((item, false));
        }
    }
    if let Some(arr) = payload.get("local_videos").and_then(|v| v.as_array()) {
        for item in arr.iter().filter_map(|v| v.as_str()) {
            combined.push((item, true));
        }
    }
    let mut out = Vec::new();
    for (idx, (raw_path, force_video)) in combined
        .into_iter()
        .take(crate::prompt_helpers::MAX_TRANSCRIPT_ATTACHMENTS)
        .enumerate()
    {
        if let Some(norm) = crate::prompt_helpers::normalize_local_file_path(raw_path, cwd) {
            let media_kind = if force_video {
                "video"
            } else {
                crate::prompt_helpers::infer_media_kind(&norm, None)
            };
            out.push(crate::ir::TranscriptAttachment {
                ordinal: (idx + 1) as u32,
                kind: "file".to_string(),
                media_kind: media_kind.to_string(),
                path: Some(norm),
                mime_type: None,
                data_base64: None,
            });
        }
    }
    out
}

fn enrich_codex_attachments(
    selected: &mut [TranscriptMessage],
    alternates: &[Vec<TranscriptMessage>],
) {
    if alternates.is_empty() {
        return;
    }
    let alt_maps: Vec<HashMap<(String, String, usize), Vec<crate::ir::TranscriptAttachment>>> =
        alternates
            .iter()
            .map(|msgs| {
                let mut occ: HashMap<(String, String), usize> = HashMap::new();
                let mut map = HashMap::new();
                for m in msgs.iter().filter(|m| m.role == "user") {
                    let Some(tid) = m.turn_id.as_deref().filter(|t| !t.is_empty()) else {
                        continue;
                    };
                    let base = (tid.to_string(), m.text.clone());
                    let count = *occ.entry(base.clone()).or_insert(0);
                    *occ.get_mut(&base).unwrap() = count + 1;
                    map.insert((tid.to_string(), m.text.clone(), count), m.attachments.clone());
                }
                map
            })
            .collect();

    let mut occ: HashMap<(String, String), usize> = HashMap::new();
    for msg in selected.iter_mut().filter(|m| m.role == "user") {
        let Some(tid) = msg.turn_id.as_deref().filter(|t| !t.is_empty()) else {
            continue;
        };
        let base = (tid.to_string(), msg.text.clone());
        let count = *occ.entry(base.clone()).or_insert(0);
        *occ.get_mut(&base).unwrap() = count + 1;
        if !msg.attachments.is_empty() {
            continue;
        }
        let key = (tid.to_string(), msg.text.clone(), count);
        let candidates: Vec<&Vec<crate::ir::TranscriptAttachment>> = alt_maps
            .iter()
            .filter_map(|m| m.get(&key))
            .filter(|a| !a.is_empty())
            .collect();
        if let Some(first) = candidates.first()
            && candidates.iter().all(|c| c == first)
        {
            msg.attachments = (*first).clone();
        }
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
