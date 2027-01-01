use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{BufRead, BufReader};
use std::path::Path;

use crate::driver::{
    AgentDriver, StreamDecoder, StreamState, TranscriptParser, json_non_empty_str, json_u64,
    json_value_to_compact_string, parse_timestamp_secs,
};
use crate::ir::{
    CanonicalEvent, MAX_ACTIVITY_INPUT_CHARS, MAX_ACTIVITY_OUTPUT_CHARS, StreamFinishResult,
    SubagentEvent, THINKING_ACTIVITY_NAME, THINKING_STREAM_EMIT_STRIDE_CHARS, TokenUsage,
    TranscriptDocument, TranscriptMessage, UsageTurn,
};
use crate::manifest::AgentDescriptor;

pub struct ClaudeDriver {
    descriptor: AgentDescriptor,
    transcript_parser: ClaudeTranscriptParser,
}

impl ClaudeDriver {
    pub fn new(descriptor: AgentDescriptor) -> Self {
        Self {
            descriptor,
            transcript_parser: ClaudeTranscriptParser,
        }
    }
}

impl AgentDriver for ClaudeDriver {
    fn id(&self) -> &str {
        &self.descriptor.id
    }

    fn descriptor(&self) -> &AgentDescriptor {
        &self.descriptor
    }

    fn create_stream_decoder(&self) -> Box<dyn StreamDecoder> {
        Box::new(ClaudeStreamDecoder::new())
    }

    fn transcript_parser(&self) -> Option<&dyn TranscriptParser> {
        Some(&self.transcript_parser)
    }
}

#[derive(Debug, Clone)]
struct StreamBlockState {
    activity_id: String,
    is_thinking: bool,
    name: String,
    buffer: String,
    last_emitted_len: usize,
}

pub struct ClaudeStreamDecoder {
    state: StreamState,
    usage_seen_msg_ids: HashSet<String>,
    streamed_in_msg: bool,
    msg_text: String,
    needs_separator: bool,
    seen_blocks: HashMap<String, String>,
    stream_blocks: HashMap<usize, StreamBlockState>,
}

impl ClaudeStreamDecoder {
    pub fn new() -> Self {
        Self {
            state: StreamState::new("claude"),
            usage_seen_msg_ids: HashSet::new(),
            streamed_in_msg: false,
            msg_text: String::new(),
            needs_separator: false,
            seen_blocks: HashMap::new(),
            stream_blocks: HashMap::new(),
        }
    }

    fn record_step_usage(
        &mut self,
        raw: &serde_json::Value,
        model: Option<&str>,
        msg_id: Option<&str>,
        out: &mut Vec<CanonicalEvent>,
    ) {
        let uncached = json_u64(raw, &["input_tokens", "inputTokens"]).unwrap_or(0);
        let output = json_u64(raw, &["output_tokens", "outputTokens"]).unwrap_or(0);
        let cache_read = json_u64(
            raw,
            &[
                "cache_read_input_tokens",
                "cacheReadInputTokens",
                "cache_read_tokens",
                "cacheReadTokens",
                "cached_tokens",
            ],
        );
        let cache_write = json_u64(
            raw,
            &[
                "cache_creation_input_tokens",
                "cacheCreationInputTokens",
                "cache_write_tokens",
                "cacheWriteTokens",
            ],
        )
        .unwrap_or(0);
        let step_input = uncached
            .saturating_add(cache_read.unwrap_or(0))
            .saturating_add(cache_write);
        if step_input == 0 && output == 0 && cache_read.is_none() {
            return;
        }
        let prev = self.state.usage.clone();
        if let Some(m) = model.map(str::trim).filter(|s| !s.is_empty()) {
            self.state.usage.model = Some(m.to_string());
        }
        if step_input > 0 {
            self.state.usage.last_turn_input_tokens = step_input;
            self.state.usage.last_turn_cached_input_tokens = cache_read.unwrap_or(0);
        }
        if cache_read.is_some() {
            self.state.usage.reports_cache = true;
        }
        let is_new_msg = match msg_id.filter(|s| !s.is_empty()) {
            Some(id) => self.usage_seen_msg_ids.insert(id.to_string()),
            None => true,
        };
        if is_new_msg {
            self.state.usage.input_tokens = self.state.usage.input_tokens.saturating_add(step_input);
            self.state.usage.output_tokens = self.state.usage.output_tokens.saturating_add(output);
            self.state.usage.cached_input_tokens = self
                .state
                .usage
                .cached_input_tokens
                .saturating_add(cache_read.unwrap_or(0));
            self.state.usage.cache_write_tokens =
                self.state.usage.cache_write_tokens.saturating_add(cache_write);
            self.state.usage.call_count = self.state.usage.call_count.saturating_add(1);
        } else if output > self.state.usage.output_tokens {
            self.state.usage.output_tokens = output;
        }
        self.state.emit_usage_if_changed(&prev, out);
    }

    fn record_result_usage(&mut self, val: &serde_json::Value, out: &mut Vec<CanonicalEvent>) {
        let prev = self.state.usage.clone();
        if let Some(model_usage) = val.get("modelUsage").and_then(|v| v.as_object()) {
            let mut keys: Vec<&String> = model_usage.keys().collect();
            keys.sort();
            for key in keys {
                if self.state.usage.model.is_none() && !key.trim().is_empty() {
                    self.state.usage.model = Some(key.clone());
                }
                if let Some(entry) = model_usage.get(key)
                    && let Some(cw) = json_u64(entry, &["contextWindow", "context_window"])
                    && cw > 0
                {
                    self.state.usage.context_window = Some(cw);
                    break;
                }
            }
        }
        if let Some(raw) = val.get("usage") {
            let uncached = json_u64(raw, &["input_tokens", "inputTokens"]).unwrap_or(0);
            let output = json_u64(raw, &["output_tokens", "outputTokens"]).unwrap_or(0);
            let cache_read = json_u64(
                raw,
                &[
                    "cache_read_input_tokens",
                    "cacheReadInputTokens",
                    "cache_read_tokens",
                    "cacheReadTokens",
                ],
            );
            let cache_write = json_u64(
                raw,
                &[
                    "cache_creation_input_tokens",
                    "cacheCreationInputTokens",
                    "cache_write_tokens",
                    "cacheWriteTokens",
                ],
            )
            .unwrap_or(0);
            let reasoning = json_u64(raw, &["reasoning_tokens", "reasoningTokens"]).unwrap_or(0);
            let total_in = uncached
                .saturating_add(cache_read.unwrap_or(0))
                .saturating_add(cache_write);
            if total_in > 0 || output > 0 {
                self.state.usage.input_tokens = total_in;
                self.state.usage.output_tokens = output;
                self.state.usage.cache_write_tokens = cache_write;
                self.state.usage.reasoning_tokens = reasoning;
                if let Some(cr) = cache_read {
                    self.state.usage.cached_input_tokens = cr;
                    self.state.usage.reports_cache = true;
                }
            }
        }
        self.state.emit_usage_if_changed(&prev, out);
    }

    fn maybe_emit_subagent(
        &mut self,
        id: &str,
        tool_name: &str,
        input: Option<&serde_json::Value>,
        status: &str,
        out: &mut Vec<CanonicalEvent>,
    ) {
        if !matches!(
            tool_name.to_ascii_lowercase().as_str(),
            "task" | "agent" | "subagent" | "invoke_subagent"
        ) {
            return;
        }
        let desc = input.and_then(|v| {
            json_non_empty_str(v, &["description", "prompt", "subagent_type"]).map(ToString::to_string)
        });
        let name = input
            .and_then(|v| json_non_empty_str(v, &["name", "subagent_type", "role"]).map(ToString::to_string))
            .or_else(|| Some(tool_name.to_string()));
        self.state.emit_subagent(
            SubagentEvent {
                id: id.to_string(),
                name,
                description: desc,
                status: status.to_string(),
            },
            out,
        );
    }

    fn consume_json(&mut self, val: &serde_json::Value) -> Vec<CanonicalEvent> {
        let mut out = Vec::new();
        self.state
            .capture_session_id(val.get("session_id").and_then(|v| v.as_str()), &mut out);
        let typ = val.get("type").and_then(|v| v.as_str()).unwrap_or("");

        match typ {
            "system" | "rate_limit_event" | "hook_response" | "hook_started" | "hook_progress" => {
                if let Some(model) = json_non_empty_str(val, &["model"])
                    && self.state.usage.model.is_none()
                {
                    self.state.usage.model = Some(model.to_string());
                }
                if typ == "system"
                    && val.get("subtype").and_then(|v| v.as_str()) == Some("init")
                    && let Some(arr) = val.get("tools").and_then(|v| v.as_array())
                {
                    let tools: Vec<String> = arr
                        .iter()
                        .filter_map(|v| v.as_str().map(str::to_string))
                        .collect();
                    out.push(CanonicalEvent::AvailableTools { tools });
                }
            }
            "stream_event" => {
                if let Some(ev) = val.get("event") {
                    let ev_type = ev.get("type").and_then(|v| v.as_str()).unwrap_or("");
                    match ev_type {
                        "message_start" => {
                            self.streamed_in_msg = false;
                            self.msg_text.clear();
                            self.stream_blocks.clear();
                            if !self.state.accumulated.trim().is_empty() {
                                self.needs_separator = true;
                            }
                            if let Some(msg) = ev.get("message")
                                && let Some(raw_usage) = msg.get("usage")
                            {
                                let model = msg.get("model").and_then(|v| v.as_str());
                                let msg_id = msg.get("id").and_then(|v| v.as_str());
                                self.record_step_usage(raw_usage, model, msg_id, &mut out);
                            }
                        }
                        "content_block_start" => {
                            let block_index = ev
                                .get("index")
                                .and_then(|v| v.as_u64())
                                .map(|v| v as usize);
                            if let Some(cb) = ev.get("content_block") {
                                let cb_type = cb.get("type").and_then(|v| v.as_str()).unwrap_or("");
                                if cb_type == "tool_use" {
                                    let name =
                                        cb.get("name").and_then(|v| v.as_str()).unwrap_or("tool");
                                    let activity_id = cb
                                        .get("id")
                                        .and_then(|v| v.as_str())
                                        .filter(|s| !s.is_empty())
                                        .map(ToString::to_string)
                                        .unwrap_or_else(|| self.state.next_activity_id("tool"));
                                    let initial_input = cb
                                        .get("input")
                                        .filter(|v| {
                                            !v.is_null()
                                                && v.as_object().is_none_or(|m| !m.is_empty())
                                        })
                                        .map(|v| {
                                            json_value_to_compact_string(v, MAX_ACTIVITY_INPUT_CHARS)
                                        });
                                    if let Some(idx) = block_index {
                                        self.stream_blocks.insert(
                                            idx,
                                            StreamBlockState {
                                                activity_id: activity_id.clone(),
                                                is_thinking: false,
                                                name: name.to_string(),
                                                buffer: String::new(),
                                                last_emitted_len: 0,
                                            },
                                        );
                                    }
                                    self.maybe_emit_subagent(
                                        &activity_id,
                                        name,
                                        cb.get("input"),
                                        "running",
                                        &mut out,
                                    );
                                    self.state.upsert_activity(
                                        activity_id,
                                        Some(name),
                                        initial_input,
                                        None,
                                        "running",
                                        &mut out,
                                    );
                                    self.state.emit_status(format!("Running {name}…"), &mut out);
                                } else if cb_type == "thinking" {
                                    let activity_id = self.state.next_activity_id("thinking");
                                    let initial_text = cb
                                        .get("thinking")
                                        .and_then(|v| v.as_str())
                                        .unwrap_or("");
                                    if let Some(idx) = block_index {
                                        self.stream_blocks.insert(
                                            idx,
                                            StreamBlockState {
                                                activity_id: activity_id.clone(),
                                                is_thinking: true,
                                                name: THINKING_ACTIVITY_NAME.to_string(),
                                                buffer: initial_text.to_string(),
                                                last_emitted_len: initial_text.len(),
                                            },
                                        );
                                    }
                                    self.state.upsert_thinking(
                                        activity_id,
                                        Some(initial_text.to_string()),
                                        "running",
                                        &mut out,
                                    );
                                    self.state.emit_status("Thinking…".to_string(), &mut out);
                                }
                            }
                        }
                        "content_block_delta" => {
                            let block_index = ev
                                .get("index")
                                .and_then(|v| v.as_u64())
                                .map(|v| v as usize);
                            if let Some(delta) = ev.get("delta") {
                                let delta_type =
                                    delta.get("type").and_then(|v| v.as_str()).unwrap_or("");
                                if delta_type == "text_delta"
                                    && let Some(text) = delta.get("text").and_then(|v| v.as_str())
                                    && !text.is_empty()
                                {
                                    self.streamed_in_msg = true;
                                    if self.needs_separator {
                                        self.needs_separator = false;
                                        self.state.append_delta("\n\n", &mut out);
                                    }
                                    self.msg_text.push_str(text);
                                    self.state.append_delta(text, &mut out);
                                } else if delta_type == "thinking_delta" {
                                    self.state.emit_status("Thinking…".to_string(), &mut out);
                                    if let Some(chunk) =
                                        delta.get("thinking").and_then(|v| v.as_str())
                                        && !chunk.is_empty()
                                        && let Some(idx) = block_index
                                    {
                                        let emit_payload = if let Some(state) =
                                            self.stream_blocks.get_mut(&idx)
                                            && state.is_thinking
                                        {
                                            if state.buffer.len() < MAX_ACTIVITY_INPUT_CHARS * 4 {
                                                state.buffer.push_str(chunk);
                                            }
                                            if state.buffer.len()
                                                >= state.last_emitted_len
                                                    + THINKING_STREAM_EMIT_STRIDE_CHARS
                                            {
                                                state.last_emitted_len = state.buffer.len();
                                                Some((
                                                    state.activity_id.clone(),
                                                    state.buffer.clone(),
                                                ))
                                            } else {
                                                None
                                            }
                                        } else {
                                            None
                                        };
                                        if let Some((act_id, text)) = emit_payload {
                                            self.state.upsert_thinking(
                                                act_id,
                                                Some(text),
                                                "running",
                                                &mut out,
                                            );
                                        }
                                    }
                                } else if delta_type == "input_json_delta"
                                    && let Some(partial) =
                                        delta.get("partial_json").and_then(|v| v.as_str())
                                    && !partial.is_empty()
                                    && let Some(idx) = block_index
                                    && let Some(state) = self.stream_blocks.get_mut(&idx)
                                    && !state.is_thinking
                                    && state.buffer.len() < MAX_ACTIVITY_INPUT_CHARS * 4
                                {
                                    state.buffer.push_str(partial);
                                }
                            }
                        }
                        "content_block_stop" => {
                            if let Some(idx) = ev
                                .get("index")
                                .and_then(|v| v.as_u64())
                                .map(|v| v as usize)
                                && let Some(state) = self.stream_blocks.remove(&idx)
                            {
                                if state.is_thinking {
                                    self.state.upsert_thinking(
                                        state.activity_id,
                                        Some(state.buffer),
                                        "completed",
                                        &mut out,
                                    );
                                } else if !state.buffer.trim().is_empty() {
                                    if let Ok(parsed) =
                                        serde_json::from_str::<serde_json::Value>(&state.buffer)
                                    {
                                        self.maybe_emit_subagent(
                                            &state.activity_id,
                                            &state.name,
                                            Some(&parsed),
                                            "running",
                                            &mut out,
                                        );
                                    }
                                    self.state.upsert_activity(
                                        state.activity_id,
                                        Some(&state.name),
                                        Some(state.buffer),
                                        None,
                                        "running",
                                        &mut out,
                                    );
                                }
                            }
                        }
                        "message_delta" | "message_stop" | "ping" => {}
                        other => {
                            self.state
                                .unknown_events
                                .record(&format!("stream_event:{other}"));
                        }
                    }
                }
            }
            "assistant" => {
                if let Some(msg) = val.get("message") {
                    let msg_id = msg.get("id").and_then(|v| v.as_str());
                    if let Some(raw_usage) = msg.get("usage") {
                        let model = msg
                            .get("model")
                            .or_else(|| val.get("model"))
                            .and_then(|v| v.as_str());
                        self.record_step_usage(raw_usage, model, msg_id, &mut out);
                    }
                    if let Some(blocks) = msg.get("content").and_then(|v| v.as_array()) {
                        let mut full_text = String::new();
                        for (idx, block) in blocks.iter().enumerate() {
                            let btype = block.get("type").and_then(|v| v.as_str()).unwrap_or("");
                            if btype == "tool_use"
                                && let Some(name) = block.get("name").and_then(|v| v.as_str())
                            {
                                let act_id = block
                                    .get("id")
                                    .and_then(|v| v.as_str())
                                    .filter(|s| !s.is_empty())
                                    .map(ToString::to_string)
                                    .unwrap_or_else(|| {
                                        msg_id
                                            .map(|id| format!("{id}#tool-{idx}"))
                                            .unwrap_or_else(|| self.state.next_activity_id("tool"))
                                    });
                                let input_str = block.get("input").map(|v| {
                                    json_value_to_compact_string(v, MAX_ACTIVITY_INPUT_CHARS)
                                });
                                let next_status = self
                                    .state
                                    .activity_indices
                                    .get(&act_id)
                                    .and_then(|&i| self.state.activities.get(i))
                                    .map(|a| a.status.clone())
                                    .unwrap_or_else(|| "running".to_string());
                                self.maybe_emit_subagent(
                                    &act_id,
                                    name,
                                    block.get("input"),
                                    &next_status,
                                    &mut out,
                                );
                                self.state.upsert_activity(
                                    act_id,
                                    Some(name),
                                    input_str,
                                    None,
                                    &next_status,
                                    &mut out,
                                );
                                self.state.emit_status(format!("Running {name}…"), &mut out);
                            } else if btype == "thinking"
                                && let Some(thinking) =
                                    block.get("thinking").and_then(|v| v.as_str())
                                && !thinking.trim().is_empty()
                            {
                                let already_tracked = self.state.activities.iter().any(|a| {
                                    a.name == THINKING_ACTIVITY_NAME && a.input == thinking
                                });
                                if !already_tracked {
                                    let act_id = msg_id
                                        .map(|id| format!("{id}#thinking-{idx}"))
                                        .unwrap_or_else(|| self.state.next_activity_id("thinking"));
                                    self.state.upsert_thinking(
                                        act_id,
                                        Some(thinking.to_string()),
                                        "completed",
                                        &mut out,
                                    );
                                }
                            }
                            if btype == "text"
                                && let Some(text) = block.get("text").and_then(|v| v.as_str())
                                && !text.is_empty()
                            {
                                if self.streamed_in_msg {
                                    full_text.push_str(text);
                                } else {
                                    let key = msg_id
                                        .map(|id| format!("{id}#{idx}"))
                                        .unwrap_or_else(|| format!("anon#{idx}:{}", text.len()));
                                    if let Some(prev) = self.seen_blocks.get(&key) {
                                        if text.len() > prev.len()
                                            && text.starts_with(prev.as_str())
                                        {
                                            let suffix = &text[prev.len()..];
                                            self.seen_blocks.insert(key, text.to_string());
                                            self.state.append_delta(suffix, &mut out);
                                        }
                                    } else {
                                        self.seen_blocks.insert(key, text.to_string());
                                        if !self.state.accumulated.trim().is_empty() {
                                            self.state.append_delta("\n\n", &mut out);
                                        }
                                        self.state.append_delta(text, &mut out);
                                    }
                                }
                            }
                        }
                        if self.streamed_in_msg
                            && full_text.len() > self.msg_text.len()
                            && full_text.starts_with(self.msg_text.as_str())
                        {
                            let suffix = &full_text[self.msg_text.len()..];
                            self.msg_text.push_str(suffix);
                            self.state.append_delta(suffix, &mut out);
                        }
                    }
                }
            }
            "user" => {
                if let Some(blocks) = val
                    .get("message")
                    .and_then(|m| m.get("content"))
                    .and_then(|v| v.as_array())
                {
                    for block in blocks {
                        if block.get("type").and_then(|v| v.as_str()) == Some("tool_result")
                            && let Some(tool_id) = block.get("tool_use_id").and_then(|v| v.as_str())
                        {
                            let output_str = block.get("content").map(|v| {
                                json_value_to_compact_string(v, MAX_ACTIVITY_OUTPUT_CHARS)
                            });
                            let is_err = block
                                .get("is_error")
                                .and_then(|v| v.as_bool())
                                .unwrap_or(false);
                            let status = if is_err { "failed" } else { "completed" };
                            if let Some(sub) = self
                                .state
                                .subagents
                                .iter()
                                .find(|s| s.id == tool_id)
                                .cloned()
                            {
                                self.state.emit_subagent(
                                    SubagentEvent {
                                        status: status.to_string(),
                                        ..sub
                                    },
                                    &mut out,
                                );
                            }
                            self.state.upsert_activity(
                                tool_id.to_string(),
                                None,
                                None,
                                output_str,
                                status,
                                &mut out,
                            );
                        }
                    }
                }
            }
            "result" => {
                self.record_result_usage(val, &mut out);
                if val.get("is_error").and_then(|v| v.as_bool()) == Some(true) {
                    let err_msg = val
                        .get("result")
                        .or_else(|| val.get("error"))
                        .or_else(|| val.get("message"))
                        .and_then(|v| {
                            v.as_str().or_else(|| v.get("message").and_then(|m| m.as_str()))
                        })
                        .filter(|s| !s.trim().is_empty())
                        .map(str::to_string)
                        .or_else(|| {
                            val.get("errors").and_then(|v| v.as_array()).and_then(|arr| {
                                let parts: Vec<&str> = arr
                                    .iter()
                                    .filter_map(|e| e.as_str())
                                    .filter(|s| !s.is_empty())
                                    .collect();
                                if parts.is_empty() {
                                    None
                                } else {
                                    Some(parts.join("\n"))
                                }
                            })
                        });
                    if let Some(err) = err_msg {
                        self.state.emit_error(err, &mut out);
                    }
                }
                if self.state.accumulated.trim().is_empty()
                    && let Some(res) = val.get("result").and_then(|v| v.as_str())
                    && !res.trim().is_empty()
                {
                    self.state.append_delta(res.trim(), &mut out);
                }
            }
            "" => {
                // Single-JSON fallback when `type` is absent.
                if self.state.accumulated.trim().is_empty()
                    && let Some(res) = val.get("result").and_then(|v| v.as_str())
                    && !res.trim().is_empty()
                {
                    self.state.append_delta(res.trim(), &mut out);
                }
            }
            other => {
                self.state.unknown_events.record(other);
                if self.state.accumulated.trim().is_empty()
                    && let Some(res) = val.get("result").and_then(|v| v.as_str())
                    && !res.trim().is_empty()
                {
                    self.state.append_delta(res.trim(), &mut out);
                }
            }
        }
        out
    }
}

impl Default for ClaudeStreamDecoder {
    fn default() -> Self {
        Self::new()
    }
}

impl StreamDecoder for ClaudeStreamDecoder {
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

/// On-disk Claude-like JSONL transcript parser (shared by Claude & Cursor JSONL transcripts).
pub struct ClaudeTranscriptParser;

impl ClaudeTranscriptParser {
    pub fn add_anthropic_usage(
        raw: Option<&serde_json::Value>,
        model: Option<&str>,
        usage: &mut TokenUsage,
    ) {
        let Some(raw) = raw else { return };
        let uncached = json_u64(raw, &["input_tokens", "inputTokens"]).unwrap_or(0);
        let output = json_u64(raw, &["output_tokens", "outputTokens"]).unwrap_or(0);
        let cache_read = json_u64(
            raw,
            &[
                "cache_read_input_tokens",
                "cacheReadInputTokens",
                "cache_read_tokens",
                "cacheReadTokens",
                "cached_tokens",
            ],
        );
        let cache_create = json_u64(
            raw,
            &[
                "cache_creation_input_tokens",
                "cacheCreationInputTokens",
                "cache_write_tokens",
                "cacheWriteTokens",
            ],
        )
        .unwrap_or(0);
        let reasoning = json_u64(raw, &["reasoning_tokens", "reasoningTokens"]).unwrap_or(0);
        if uncached == 0 && output == 0 && cache_read.is_none() && cache_create == 0 {
            return;
        }
        let step_input = uncached
            .saturating_add(cache_read.unwrap_or(0))
            .saturating_add(cache_create);
        usage.input_tokens = usage.input_tokens.saturating_add(step_input);
        usage.output_tokens = usage.output_tokens.saturating_add(output);
        usage.cache_write_tokens = usage.cache_write_tokens.saturating_add(cache_create);
        usage.reasoning_tokens = usage.reasoning_tokens.saturating_add(reasoning);
        if step_input > 0 {
            usage.last_turn_input_tokens = step_input;
            usage.last_turn_cached_input_tokens = cache_read.unwrap_or(0);
        }
        if let Some(cr) = cache_read {
            usage.cached_input_tokens = usage.cached_input_tokens.saturating_add(cr);
            usage.reports_cache = true;
        }
        usage.call_count = usage.call_count.saturating_add(1);
        if let Some(m) = model.map(str::trim).filter(|s| !s.is_empty()) {
            usage.model = Some(m.to_string());
        }
    }

    fn first_model_from_model_usage(val: Option<&serde_json::Value>) -> Option<String> {
        let obj = val?.as_object()?;
        let mut keys: Vec<&String> = obj.keys().collect();
        keys.sort();
        keys.into_iter()
            .find(|k| !k.trim().is_empty())
            .cloned()
    }

    fn first_context_window(val: Option<&serde_json::Value>) -> Option<u64> {
        let obj = val?.as_object()?;
        let mut keys: Vec<&String> = obj.keys().collect();
        keys.sort();
        for key in keys {
            if let Some(entry) = obj.get(key)
                && let Some(cw) = json_u64(entry, &["contextWindow", "context_window"])
                && cw > 0
            {
                return Some(cw);
            }
        }
        None
    }

    pub fn parse_claude_like_usage(path: &Path) -> Option<TokenUsage> {
        let file = File::open(path).ok()?;
        let reader = BufReader::new(file);
        let mut from_results = TokenUsage::default();
        let mut from_assistants = TokenUsage::default();
        let mut reported_cw: Option<u64> = None;

        for line in reader.lines().map_while(Result::ok) {
            if !line.contains("\"usage\"") && !line.contains("\"modelUsage\"") {
                continue;
            }
            let Ok(json) = serde_json::from_str::<serde_json::Value>(&line) else {
                continue;
            };
            let typ = json.get("type").and_then(|v| v.as_str());
            if typ == Some("result") {
                if let Some(cw) = Self::first_context_window(json.get("modelUsage")) {
                    reported_cw = Some(cw);
                }
                let model = json_non_empty_str(&json, &["model"])
                    .map(ToString::to_string)
                    .or_else(|| Self::first_model_from_model_usage(json.get("modelUsage")));
                Self::add_anthropic_usage(json.get("usage"), model.as_deref(), &mut from_results);
                continue;
            }
            if typ == Some("assistant") || typ.is_none() {
                let message = json.get("message").unwrap_or(&json);
                let model = json_non_empty_str(message, &["model"])
                    .or_else(|| json_non_empty_str(&json, &["model"]));
                Self::add_anthropic_usage(message.get("usage"), model, &mut from_assistants);
            }
        }

        if from_results.has_data() {
            if from_assistants.last_turn_input_tokens > 0 {
                from_results.last_turn_input_tokens = from_assistants.last_turn_input_tokens;
                from_results.last_turn_cached_input_tokens =
                    from_assistants.last_turn_cached_input_tokens;
            }
            if let Some(cw) = reported_cw {
                from_results.context_window = Some(cw);
            }
            return Some(from_results);
        }
        if from_assistants.has_data() {
            if let Some(cw) = reported_cw {
                from_assistants.context_window = Some(cw);
            }
            return Some(from_assistants);
        }
        None
    }

    pub fn parse_claude_like_turns(path: &Path, fallback_epoch_secs: f64) -> Vec<UsageTurn> {
        let Ok(file) = File::open(path) else {
            return Vec::new();
        };
        let reader = BufReader::new(file);
        let mut result_turns: Vec<UsageTurn> = Vec::new();
        let mut assistant_order: Vec<String> = Vec::new();
        let mut assistant_by_key: HashMap<String, UsageTurn> = HashMap::new();
        let mut anon_index: usize = 0;

        for line in reader.lines().map_while(Result::ok) {
            if !line.contains("\"usage\"") && !line.contains("\"modelUsage\"") {
                continue;
            }
            let Ok(json) = serde_json::from_str::<serde_json::Value>(&line) else {
                continue;
            };
            let typ = json.get("type").and_then(|v| v.as_str());
            let ts = parse_timestamp_secs(json.get("timestamp")).unwrap_or(fallback_epoch_secs);

            if typ == Some("result") {
                let mut usage = TokenUsage::default();
                let model = json_non_empty_str(&json, &["model"])
                    .map(ToString::to_string)
                    .or_else(|| Self::first_model_from_model_usage(json.get("modelUsage")));
                Self::add_anthropic_usage(json.get("usage"), model.as_deref(), &mut usage);
                if usage.has_data() {
                    result_turns.push(UsageTurn {
                        timestamp_secs: ts,
                        model: usage.model,
                        input_tokens: usage.input_tokens,
                        output_tokens: usage.output_tokens,
                        cache_read_tokens: usage.cached_input_tokens,
                        cache_write_tokens: usage.cache_write_tokens,
                        call_count: 1,
                        reports_cache: usage.reports_cache,
                    });
                }
                continue;
            }

            if typ == Some("assistant") || typ.is_none() {
                let message = json.get("message").unwrap_or(&json);
                let mut usage = TokenUsage::default();
                let model = json_non_empty_str(message, &["model"])
                    .or_else(|| json_non_empty_str(&json, &["model"]));
                Self::add_anthropic_usage(message.get("usage"), model, &mut usage);
                if !usage.has_data() {
                    continue;
                }
                let turn = UsageTurn {
                    timestamp_secs: ts,
                    model: usage.model,
                    input_tokens: usage.input_tokens,
                    output_tokens: usage.output_tokens,
                    cache_read_tokens: usage.cached_input_tokens,
                    cache_write_tokens: usage.cache_write_tokens,
                    call_count: 1,
                    reports_cache: usage.reports_cache,
                };
                if let Some(msg_id) = json_non_empty_str(message, &["id"]) {
                    if let Some(existing) = assistant_by_key.get_mut(msg_id) {
                        if turn.total_tokens() >= existing.total_tokens() {
                            *existing = turn;
                        }
                    } else {
                        assistant_order.push(msg_id.to_string());
                        assistant_by_key.insert(msg_id.to_string(), turn);
                    }
                } else {
                    let key = format!("anon:{anon_index}");
                    anon_index += 1;
                    assistant_order.push(key.clone());
                    assistant_by_key.insert(key, turn);
                }
            }
        }

        if !result_turns.is_empty() {
            return result_turns;
        }
        assistant_order
            .into_iter()
            .filter_map(|k| assistant_by_key.remove(&k))
            .collect()
    }

    pub fn parse_claude_like_transcript(agent_id: &str, path: &Path) -> Option<TranscriptDocument> {
        let file = File::open(path).ok()?;
        let reader = BufReader::new(file);
        let is_cursor = agent_id == "cursor";
        let include_sidechain =
            !is_cursor && crate::prompt_helpers::is_claude_subagent_transcript_path(path);
        let mut doc = TranscriptDocument {
            agent_id: agent_id.to_string(),
            ..Default::default()
        };
        let mut seq = 0usize;
        let mut cursor_turn_index = 0usize;
        let mut active_turn_id: Option<String> = None;
        let mut pending_local_command_caveat = false;

        for line in reader.lines().map_while(Result::ok) {
            let trimmed = line.trim();
            if !trimmed.starts_with('{') {
                continue;
            }
            let Ok(json) = serde_json::from_str::<serde_json::Value>(trimmed) else {
                continue;
            };
            if doc.session_id.is_none() {
                doc.session_id = json_non_empty_str(&json, &["sessionId", "session_id"])
                    .map(ToString::to_string);
            }
            let msg = json.get("message").unwrap_or(&json);
            if doc.model.is_none() {
                doc.model = json_non_empty_str(msg, &["model"]).map(ToString::to_string);
            }

            if !is_cursor {
                if json.get("type").and_then(|v| v.as_str()) == Some("user") {
                    let raw_user = extract_anthropic_text(msg.get("content"));
                    let trimmed_raw = raw_user.trim();
                    if trimmed_raw.starts_with("<local-command-caveat>") {
                        pending_local_command_caveat = true;
                        continue;
                    }
                    if trimmed_raw.starts_with("<local-command-stdout>")
                        || trimmed_raw.starts_with("<local-command-stderr>")
                    {
                        pending_local_command_caveat = false;
                        continue;
                    }
                    if pending_local_command_caveat
                        && (trimmed_raw.starts_with("<command-name>")
                            || trimmed_raw.starts_with("<command-message>"))
                        && !crate::prompt_helpers::is_claude_prompt_capable_command_with_args(
                            trimmed_raw,
                        )
                    {
                        pending_local_command_caveat = false;
                        continue;
                    }
                }

                if let Some(prompt) =
                    crate::prompt_helpers::extract_claude_prompt_record(&json, include_sidechain)
                {
                    pending_local_command_caveat = false;
                    let turn_id = if prompt.turn_id.is_empty() {
                        None
                    } else {
                        Some(prompt.turn_id)
                    };
                    active_turn_id = turn_id.clone();
                    let id = json_non_empty_str(&json, &["uuid", "id"])
                        .or_else(|| json_non_empty_str(msg, &["id"]))
                        .map(ToString::to_string)
                        .unwrap_or_else(|| format!("{agent_id}-{seq}"));
                    seq += 1;
                    let ts = parse_timestamp_secs(json.get("timestamp")).or_else(|| {
                        prompt
                            .attachment_timestamp
                            .as_ref()
                            .and_then(|v| parse_timestamp_secs(Some(v)))
                    });
                    doc.messages.push(TranscriptMessage {
                        id,
                        role: "user".to_string(),
                        text: prompt.text,
                        turn_id,
                        timestamp_secs: ts,
                        attachments: prompt.attachments,
                    });
                    continue;
                }
            }

            let typ = json
                .get("type")
                .or_else(|| json.get("role"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if typ != "user" && typ != "assistant" {
                continue;
            }
            if !is_cursor {
                if typ == "user" {
                    // Handled above by `extract_claude_prompt_record`; ignore non-visible user rows.
                    continue;
                }
                if !include_sidechain
                    && json.get("isSidechain").and_then(|v| v.as_bool()) == Some(true)
                {
                    continue;
                }
                if json.get("isMeta").and_then(|v| v.as_bool()) == Some(true) {
                    continue;
                }
            }
            let raw_text = extract_anthropic_text(msg.get("content"));
            let (text, attachments) = if typ == "user" {
                let attachments =
                    crate::prompt_helpers::extract_cursor_prompt_attachments(&raw_text);
                if crate::prompt_helpers::is_internal_user_text(&raw_text) && attachments.is_empty()
                {
                    continue;
                }
                let cleaned = crate::prompt_helpers::strip_prompt_wrappers(&raw_text);
                (cleaned, attachments)
            } else {
                pending_local_command_caveat = false;
                (raw_text.trim().to_string(), Vec::new())
            };
            if text.trim().is_empty() && attachments.is_empty() {
                continue;
            }
            if is_cursor && typ == "user" {
                cursor_turn_index += 1;
                active_turn_id = json_non_empty_str(&json, &["promptId", "uuid"])
                    .map(ToString::to_string)
                    .or_else(|| Some(format!("cursor-turn-{cursor_turn_index}")));
            }
            let id = json_non_empty_str(&json, &["uuid", "id"])
                .or_else(|| json_non_empty_str(msg, &["id"]))
                .map(ToString::to_string)
                .unwrap_or_else(|| format!("{agent_id}-{seq}"));
            seq += 1;
            doc.messages.push(TranscriptMessage {
                id,
                role: typ.to_string(),
                text,
                turn_id: active_turn_id.clone(),
                timestamp_secs: parse_timestamp_secs(json.get("timestamp")),
                attachments,
            });
        }
        doc.usage = Self::parse_claude_like_usage(path);
        Some(doc)
    }
}

impl TranscriptParser for ClaudeTranscriptParser {
    fn parse_token_usage(&self, path: &Path) -> Option<TokenUsage> {
        Self::parse_claude_like_usage(path)
    }

    fn parse_token_usage_turns(&self, path: &Path, fallback_epoch_secs: f64) -> Vec<UsageTurn> {
        Self::parse_claude_like_turns(path, fallback_epoch_secs)
    }

    fn parse_transcript(&self, path: &Path) -> Option<TranscriptDocument> {
        Self::parse_claude_like_transcript("claude", path)
    }
}

fn extract_anthropic_text(content: Option<&serde_json::Value>) -> String {
    let Some(content) = content else {
        return String::new();
    };
    if let Some(s) = content.as_str() {
        return s.to_string();
    }
    if let Some(arr) = content.as_array() {
        let mut parts = Vec::new();
        for block in arr {
            if block.get("type").and_then(|v| v.as_str()) == Some("text")
                && let Some(t) = block.get("text").and_then(|v| v.as_str())
                && !t.is_empty()
            {
                parts.push(t);
            }
        }
        return parts.join("\n");
    }
    String::new()
}
