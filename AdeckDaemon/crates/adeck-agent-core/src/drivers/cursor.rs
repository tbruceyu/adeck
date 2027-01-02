use std::collections::HashMap;
use std::path::Path;

use crate::driver::{
    AgentDriver, StreamDecoder, StreamState, TranscriptParser, json_non_empty_str, json_u64,
    json_value_to_compact_string,
};
use crate::drivers::claude::ClaudeTranscriptParser;
use crate::ir::{
    CanonicalEvent, MAX_ACTIVITY_INPUT_CHARS, MAX_ACTIVITY_OUTPUT_CHARS, StreamFinishResult,
    SubagentEvent, THINKING_STREAM_EMIT_STRIDE_CHARS, TokenUsage, TranscriptDocument, UsageTurn,
};
use crate::manifest::AgentDescriptor;

pub struct CursorDriver {
    descriptor: AgentDescriptor,
    transcript_parser: CursorTranscriptParser,
}

impl CursorDriver {
    pub fn new(descriptor: AgentDescriptor) -> Self {
        Self {
            descriptor,
            transcript_parser: CursorTranscriptParser,
        }
    }
}

impl AgentDriver for CursorDriver {
    fn id(&self) -> &str {
        &self.descriptor.id
    }

    fn descriptor(&self) -> &AgentDescriptor {
        &self.descriptor
    }

    fn create_stream_decoder(&self) -> Box<dyn StreamDecoder> {
        Box::new(CursorStreamDecoder::new())
    }

    fn transcript_parser(&self) -> Option<&dyn TranscriptParser> {
        Some(&self.transcript_parser)
    }
}

/// Dedicated streaming decoder for `cursor-agent -p --output-format stream-json --trust`.
/// Handles Cursor's native top-level `tool_call` (`started` / `completed`), `thinking`
/// (`delta` / `completed`), `system` (`init`), `assistant`, and `result` (with
/// `cacheReadTokens` / `cacheWriteTokens` / `reasoningTokens`).
pub struct CursorStreamDecoder {
    state: StreamState,
    seen_assistant_blocks: HashMap<String, String>,
    active_thinking_id: Option<String>,
    active_thinking_buf: String,
    active_thinking_last_emitted: usize,
}

impl CursorStreamDecoder {
    pub fn new() -> Self {
        Self {
            state: StreamState::new("cursor"),
            seen_assistant_blocks: HashMap::new(),
            active_thinking_id: None,
            active_thinking_buf: String::new(),
            active_thinking_last_emitted: 0,
        }
    }

    fn consume_json(&mut self, val: &serde_json::Value) -> Vec<CanonicalEvent> {
        let mut out = Vec::new();
        self.state.capture_session_id(
            json_non_empty_str(val, &["session_id", "conversation_id"]),
            &mut out,
        );

        let typ = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
        match typ {
            "system" => {
                if let Some(model) = json_non_empty_str(val, &["model"]) {
                    self.state.usage.model = Some(model.to_string());
                }
                if val.get("subtype").and_then(|v| v.as_str()) == Some("init")
                    && let Some(arr) = val.get("tools").and_then(|v| v.as_array())
                {
                    let tools: Vec<String> = arr
                        .iter()
                        .filter_map(|v| v.as_str().map(str::to_string))
                        .collect();
                    out.push(CanonicalEvent::AvailableTools { tools });
                }
            }
            "user" => {
                // Cursor echoes the initial user prompt and may also emit tool_result blocks.
                if let Some(blocks) = val
                    .get("message")
                    .and_then(|m| m.get("content"))
                    .and_then(|v| v.as_array())
                {
                    for block in blocks {
                        if block.get("type").and_then(|v| v.as_str()) == Some("tool_result")
                            && let Some(tool_id) = block.get("tool_use_id").and_then(|v| v.as_str())
                        {
                            let output = block.get("content").map(|v| {
                                json_value_to_compact_string(v, MAX_ACTIVITY_OUTPUT_CHARS)
                            });
                            let is_err = block
                                .get("is_error")
                                .and_then(|v| v.as_bool())
                                .unwrap_or(false);
                            self.state.upsert_activity(
                                tool_id.to_string(),
                                None,
                                None,
                                output,
                                if is_err { "failed" } else { "completed" },
                                &mut out,
                            );
                        }
                    }
                }
            }
            "thinking" => {
                self.handle_thinking(val, &mut out);
            }
            "tool_call" => {
                self.handle_tool_call(val, &mut out);
            }
            "assistant" => {
                self.handle_assistant(val, &mut out);
            }
            "result" => {
                self.handle_result(val, &mut out);
            }
            "" => {
                if self.state.accumulated.trim().is_empty()
                    && let Some(res) = val.get("result").and_then(|v| v.as_str())
                    && !res.trim().is_empty()
                {
                    self.state.append_delta(res.trim(), &mut out);
                }
            }
            other => {
                self.state.unknown_events.record(other);
            }
        }
        out
    }

    fn handle_thinking(&mut self, val: &serde_json::Value, out: &mut Vec<CanonicalEvent>) {
        let subtype = val.get("subtype").and_then(|v| v.as_str()).unwrap_or("");
        let chunk = json_non_empty_str(val, &["text", "thinking", "delta"]).unwrap_or("");

        if subtype == "completed" {
            if !chunk.is_empty() && !self.active_thinking_buf.ends_with(chunk) {
                self.active_thinking_buf.push_str(chunk);
            }
            let id = self
                .active_thinking_id
                .take()
                .unwrap_or_else(|| self.state.next_activity_id("cursor-thinking"));
            let final_text = std::mem::take(&mut self.active_thinking_buf);
            self.active_thinking_last_emitted = 0;
            if !final_text.trim().is_empty() {
                self.state
                    .upsert_thinking(id, Some(final_text), "completed", out);
            }
            return;
        }

        let id = self
            .active_thinking_id
            .get_or_insert_with(|| self.state.next_activity_id("cursor-thinking"))
            .clone();
        if !chunk.is_empty() && self.active_thinking_buf.len() < MAX_ACTIVITY_INPUT_CHARS * 4 {
            self.active_thinking_buf.push_str(chunk);
        }
        self.state.emit_status("Thinking…".to_string(), out);

        let should_emit = self.active_thinking_last_emitted == 0
            || self.active_thinking_buf.len()
                >= self.active_thinking_last_emitted + THINKING_STREAM_EMIT_STRIDE_CHARS
            || subtype.is_empty();
        if should_emit && !self.active_thinking_buf.trim().is_empty() {
            self.active_thinking_last_emitted = self.active_thinking_buf.len();
            let status = if subtype == "delta" {
                "running"
            } else {
                "completed"
            };
            self.state.upsert_thinking(
                id,
                Some(self.active_thinking_buf.clone()),
                status,
                out,
            );
            if status == "completed" {
                self.active_thinking_id = None;
                self.active_thinking_buf.clear();
                self.active_thinking_last_emitted = 0;
            }
        }
    }

    fn handle_tool_call(&mut self, val: &serde_json::Value, out: &mut Vec<CanonicalEvent>) {
        // Close any open thinking block before a tool call begins.
        if let Some(tid) = self.active_thinking_id.take() {
            let text = std::mem::take(&mut self.active_thinking_buf);
            self.active_thinking_last_emitted = 0;
            if !text.trim().is_empty() {
                self.state
                    .upsert_thinking(tid, Some(text), "completed", out);
            }
        }

        let subtype = val.get("subtype").and_then(|v| v.as_str()).unwrap_or("");
        let tool_call = val.get("tool_call").unwrap_or(val);
        let call_id = json_non_empty_str(val, &["call_id", "tool_call_id", "id"])
            .or_else(|| json_non_empty_str(tool_call, &["toolCallId", "call_id", "id"]))
            .map(ToString::to_string)
            .unwrap_or_else(|| self.state.next_activity_id("cursor-tool"));

        let decoded = decode_cursor_tool_call(tool_call);
        let is_completed = subtype.eq_ignore_ascii_case("completed")
            || subtype.eq_ignore_ascii_case("done")
            || decoded.has_result;
        let status = if is_completed {
            if decoded.failed { "failed" } else { "completed" }
        } else {
            "running"
        };

        if decoded.is_subagent {
            self.state.emit_subagent(
                SubagentEvent {
                    id: call_id.clone(),
                    name: Some(decoded.name.clone()),
                    description: decoded.input.clone(),
                    status: status.to_string(),
                },
                out,
            );
        }

        self.state.upsert_activity(
            call_id,
            Some(&decoded.name),
            decoded.input,
            decoded.output,
            status,
            out,
        );
        if !is_completed {
            self.state
                .emit_status(format!("Running {}…", decoded.name), out);
        }
    }

    fn handle_assistant(&mut self, val: &serde_json::Value, out: &mut Vec<CanonicalEvent>) {
        if let Some(tid) = self.active_thinking_id.take() {
            let text = std::mem::take(&mut self.active_thinking_buf);
            self.active_thinking_last_emitted = 0;
            if !text.trim().is_empty() {
                self.state
                    .upsert_thinking(tid, Some(text), "completed", out);
            }
        }

        let Some(msg) = val.get("message") else {
            return;
        };
        let msg_id = msg
            .get("id")
            .or_else(|| val.get("model_call_id"))
            .and_then(|v| v.as_str());
        if let Some(raw_usage) = msg.get("usage") {
            let model = msg
                .get("model")
                .or_else(|| val.get("model"))
                .and_then(|v| v.as_str());
            self.record_usage(raw_usage, model, true, out);
        }
        let Some(blocks) = msg.get("content").and_then(|v| v.as_array()) else {
            return;
        };

        for (idx, block) in blocks.iter().enumerate() {
            let btype = block.get("type").and_then(|v| v.as_str()).unwrap_or("");
            match btype {
                "text" => {
                    let Some(text) = block.get("text").and_then(|v| v.as_str()) else {
                        continue;
                    };
                    if text.is_empty() {
                        continue;
                    }
                    // When Cursor runs with `--stream-partial-output`, it emits incremental
                    // assistant text chunks without a shared message.id followed by one final
                    // assistant message containing the full accumulated text.
                    if val.get("timestamp_ms").is_some() && msg_id.is_none() {
                        self.state.append_delta(text, out);
                        continue;
                    }
                    if !self.state.accumulated.is_empty()
                        && (self.state.accumulated == text
                            || self.state.accumulated.ends_with(text))
                    {
                        continue;
                    }
                    if !self.state.accumulated.is_empty()
                        && text.len() > self.state.accumulated.len()
                        && text.starts_with(self.state.accumulated.as_str())
                    {
                        let suffix = text[self.state.accumulated.len()..].to_string();
                        self.state.append_delta(&suffix, out);
                        continue;
                    }

                    let key = msg_id
                        .map(|id| format!("{id}#{idx}"))
                        .unwrap_or_else(|| format!("cursor-anon#{idx}:{}", text.len()));
                    if let Some(prev) = self.seen_assistant_blocks.get(&key) {
                        if text.len() > prev.len() && text.starts_with(prev.as_str()) {
                            let suffix = &text[prev.len()..];
                            self.seen_assistant_blocks.insert(key, text.to_string());
                            self.state.append_delta(suffix, out);
                        }
                    } else {
                        self.seen_assistant_blocks.insert(key, text.to_string());
                        if !self.state.accumulated.trim().is_empty() {
                            self.state.append_delta("\n\n", out);
                        }
                        self.state.append_delta(text, out);
                    }
                }
                "thinking" => {
                    if let Some(thinking) = block.get("thinking").and_then(|v| v.as_str())
                        && !thinking.trim().is_empty()
                    {
                        let id = self.state.next_activity_id("cursor-thinking");
                        self.state
                            .upsert_thinking(id, Some(thinking.to_string()), "completed", out);
                    }
                }
                "tool_use" => {
                    if let Some(name) = block.get("name").and_then(|v| v.as_str()) {
                        let id = block
                            .get("id")
                            .and_then(|v| v.as_str())
                            .filter(|s| !s.is_empty())
                            .map(ToString::to_string)
                            .unwrap_or_else(|| self.state.next_activity_id("cursor-tool"));
                        let input = block
                            .get("input")
                            .map(|v| json_value_to_compact_string(v, MAX_ACTIVITY_INPUT_CHARS));
                        self.state
                            .upsert_activity(id, Some(name), input, None, "running", out);
                        self.state.emit_status(format!("Running {name}…"), out);
                    }
                }
                _ => {}
            }
        }
    }

    fn handle_result(&mut self, val: &serde_json::Value, out: &mut Vec<CanonicalEvent>) {
        if let Some(raw_usage) = val.get("usage") {
            let model = json_non_empty_str(val, &["model"]);
            self.record_usage(raw_usage, model, false, out);
        }
        if val.get("is_error").and_then(|v| v.as_bool()) == Some(true)
            && let Some(err) = val
                .get("result")
                .or_else(|| val.get("error"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
        {
            self.state.emit_error(err.to_string(), out);
        }
        if self.state.accumulated.trim().is_empty()
            && let Some(res) = val.get("result").and_then(|v| v.as_str())
            && !res.trim().is_empty()
        {
            self.state.append_delta(res.trim(), out);
        }
    }

    fn record_usage(
        &mut self,
        raw: &serde_json::Value,
        model: Option<&str>,
        is_step: bool,
        out: &mut Vec<CanonicalEvent>,
    ) {
        let uncached = json_u64(raw, &["inputTokens", "input_tokens"]).unwrap_or(0);
        let output = json_u64(raw, &["outputTokens", "output_tokens"]).unwrap_or(0);
        let cache_read = json_u64(
            raw,
            &[
                "cacheReadTokens",
                "cache_read_tokens",
                "cache_read_input_tokens",
                "cacheReadInputTokens",
            ],
        );
        let cache_write = json_u64(
            raw,
            &[
                "cacheWriteTokens",
                "cache_write_tokens",
                "cache_creation_input_tokens",
                "cacheCreationInputTokens",
            ],
        )
        .unwrap_or(0);
        let reasoning = json_u64(raw, &["reasoningTokens", "reasoning_tokens"]).unwrap_or(0);

        let total_input = uncached
            .saturating_add(cache_read.unwrap_or(0))
            .saturating_add(cache_write);
        if total_input == 0 && output == 0 && cache_read.is_none() && reasoning == 0 {
            return;
        }
        let prev = self.state.usage.clone();
        if let Some(m) = model.map(str::trim).filter(|s| !s.is_empty()) {
            self.state.usage.model = Some(m.to_string());
        }
        if is_step {
            self.state.usage.input_tokens =
                self.state.usage.input_tokens.saturating_add(total_input);
            self.state.usage.output_tokens = self.state.usage.output_tokens.saturating_add(output);
            self.state.usage.cache_write_tokens =
                self.state.usage.cache_write_tokens.saturating_add(cache_write);
            self.state.usage.reasoning_tokens =
                self.state.usage.reasoning_tokens.saturating_add(reasoning);
            if total_input > 0 {
                self.state.usage.last_turn_input_tokens = total_input;
                self.state.usage.last_turn_cached_input_tokens = cache_read.unwrap_or(0);
            }
            if let Some(cr) = cache_read {
                self.state.usage.cached_input_tokens =
                    self.state.usage.cached_input_tokens.saturating_add(cr);
                self.state.usage.reports_cache = true;
            }
            self.state.usage.call_count = self.state.usage.call_count.saturating_add(1);
        } else {
            self.state.usage.input_tokens = total_input;
            self.state.usage.output_tokens = output;
            self.state.usage.cache_write_tokens = cache_write;
            self.state.usage.reasoning_tokens = reasoning;
            if let Some(cr) = cache_read {
                self.state.usage.cached_input_tokens = cr;
                self.state.usage.reports_cache = true;
            }
        }
        self.state.emit_usage_if_changed(&prev, out);
    }
}

impl Default for CursorStreamDecoder {
    fn default() -> Self {
        Self::new()
    }
}

impl StreamDecoder for CursorStreamDecoder {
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

    fn finish(mut self: Box<Self>, stderr: &str) -> StreamFinishResult {
        if let Some(tid) = self.active_thinking_id.take() {
            let text = std::mem::take(&mut self.active_thinking_buf);
            if !text.trim().is_empty() {
                let mut ignored = Vec::new();
                self.state
                    .upsert_thinking(tid, Some(text), "completed", &mut ignored);
            }
        }
        self.state.finish(stderr)
    }
}

struct DecodedCursorToolCall {
    name: String,
    input: Option<String>,
    output: Option<String>,
    has_result: bool,
    failed: bool,
    is_subagent: bool,
}

fn decode_cursor_tool_call(tool_call: &serde_json::Value) -> DecodedCursorToolCall {
    let Some(obj) = tool_call.as_object() else {
        return DecodedCursorToolCall {
            name: "Tool".to_string(),
            input: None,
            output: None,
            has_result: false,
            failed: false,
            is_subagent: false,
        };
    };

    // Generic function-style fallback (`{ "function": { "name": "...", "arguments": ... } }`).
    if let Some(func) = obj.get("function").and_then(|v| v.as_object()) {
        let name = func
            .get("name")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("Tool")
            .to_string();
        let input = func
            .get("arguments")
            .or_else(|| func.get("args"))
            .map(|v| json_value_to_compact_string(v, MAX_ACTIVITY_INPUT_CHARS));
        return DecodedCursorToolCall {
            is_subagent: name.eq_ignore_ascii_case("task") || name.eq_ignore_ascii_case("subagent"),
            name,
            input,
            output: None,
            has_result: false,
            failed: false,
        };
    }

    // Find the protobuf oneof `<kind>ToolCall` entry inside `tool_call`.
    let metadata_keys = [
        "hookAdditionalContexts",
        "toolCallId",
        "startedAtMs",
        "completedAtMs",
    ];
    let entry = obj
        .iter()
        .find(|(k, v)| k.ends_with("ToolCall") && v.is_object())
        .or_else(|| {
            obj.iter()
                .find(|(k, v)| !metadata_keys.contains(&k.as_str()) && v.is_object())
        });

    let Some((variant_key, payload)) = entry else {
        let name = json_non_empty_str(tool_call, &["name", "tool_name", "toolName"])
            .unwrap_or("Tool")
            .to_string();
        let input = tool_call
            .get("args")
            .or_else(|| tool_call.get("input"))
            .map(|v| json_value_to_compact_string(v, MAX_ACTIVITY_INPUT_CHARS));
        return DecodedCursorToolCall {
            name,
            input,
            output: None,
            has_result: false,
            failed: false,
            is_subagent: false,
        };
    };

    let args = payload.get("args");
    let description = json_non_empty_str(payload, &["description"])
        .or_else(|| args.and_then(|a| json_non_empty_str(a, &["description"])));
    let result = payload.get("result");

    let (name, is_subagent) = normalize_cursor_tool_name(variant_key, args);
    let input = extract_cursor_tool_input(variant_key, args, description);
    let (output, failed) = extract_cursor_tool_result(result);

    DecodedCursorToolCall {
        name,
        input,
        output,
        has_result: result.is_some(),
        failed,
        is_subagent,
    }
}

fn normalize_cursor_tool_name(
    variant_key: &str,
    args: Option<&serde_json::Value>,
) -> (String, bool) {
    match variant_key {
        "shellToolCall" | "terminalToolCall" | "runTerminalCommandToolCall" => {
            ("Bash".to_string(), false)
        }
        "readToolCall" | "readFileToolCall" => ("Read".to_string(), false),
        "editToolCall" | "strReplaceToolCall" | "editFileToolCall" => ("Edit".to_string(), false),
        "writeToolCall" | "writeFileToolCall" => ("Write".to_string(), false),
        "deleteToolCall" | "deleteFileToolCall" => ("Delete".to_string(), false),
        "grepToolCall" | "ripgrepToolCall" | "grepSearchToolCall" | "searchToolCall" => {
            ("Grep".to_string(), false)
        }
        "globToolCall" | "fileSearchToolCall" | "globFileSearchToolCall" => {
            ("Glob".to_string(), false)
        }
        "lsToolCall" | "listDirToolCall" => ("LS".to_string(), false),
        "webSearchToolCall" => ("WebSearch".to_string(), false),
        "fetchToolCall" | "webFetchToolCall" => ("WebFetch".to_string(), false),
        "updateTodosToolCall" | "todoWriteToolCall" => ("TodoWrite".to_string(), false),
        "taskToolCall" | "subagentToolCall" => ("Subagent".to_string(), true),
        "mcpToolCall" => {
            let tool = args
                .and_then(|a| json_non_empty_str(a, &["toolName", "name", "tool"]))
                .unwrap_or("MCP");
            (tool.to_string(), false)
        }
        other => {
            let trimmed = other.strip_suffix("ToolCall").unwrap_or(other);
            let mut chars = trimmed.chars();
            let titled = match chars.next() {
                Some(first) => format!("{}{}", first.to_ascii_uppercase(), chars.as_str()),
                None => "Tool".to_string(),
            };
            let is_sub = trimmed.to_ascii_lowercase().contains("subagent")
                || trimmed.eq_ignore_ascii_case("task");
            (titled, is_sub)
        }
    }
}

fn extract_cursor_tool_input(
    variant_key: &str,
    args: Option<&serde_json::Value>,
    description: Option<&str>,
) -> Option<String> {
    if let Some(args) = args {
        if variant_key == "askQuestionToolCall"
            && let Ok(full_json) = serde_json::to_string(args)
            && !full_json.is_empty()
            && full_json != "{}"
        {
            return Some(full_json);
        }
        if variant_key == "shellToolCall"
            && let Some(cmd) = json_non_empty_str(args, &["command", "cmd"])
        {
            return Some(serde_json::json!({ "command": cmd }).to_string());
        }
        if let Some(path) = json_non_empty_str(
            args,
            &[
                "path",
                "file_path",
                "filePath",
                "targetFile",
                "target_file",
                "relativeWorkspacePath",
            ],
        ) {
            if let Some(pattern) = json_non_empty_str(args, &["pattern", "query", "globPattern"]) {
                return Some(serde_json::json!({ "pattern": pattern, "path": path }).to_string());
            }
            return Some(serde_json::json!({ "file_path": path }).to_string());
        }
        if let Some(pattern) = json_non_empty_str(
            args,
            &[
                "pattern",
                "query",
                "searchTerm",
                "globPattern",
                "url",
                "prompt",
                "command",
            ],
        ) {
            return Some(serde_json::json!({ "query": pattern }).to_string());
        }
        if let Some(desc) = description {
            return Some(desc.to_string());
        }
        let compact = json_value_to_compact_string(args, MAX_ACTIVITY_INPUT_CHARS);
        if !compact.is_empty() && compact != "{}" {
            return Some(compact);
        }
    }
    description.map(ToString::to_string)
}

fn extract_cursor_tool_result(result: Option<&serde_json::Value>) -> (Option<String>, bool) {
    let Some(result) = result else {
        return (None, false);
    };

    if let Some(err) = result.get("error").or_else(|| result.get("failure")) {
        let msg = json_non_empty_str(err, &["message", "error", "stderr"])
            .map(ToString::to_string)
            .unwrap_or_else(|| json_value_to_compact_string(err, MAX_ACTIVITY_OUTPUT_CHARS));
        return (Some(msg), true);
    }
    if let Some(rej) = result.get("rejected") {
        let msg = json_non_empty_str(rej, &["reason", "message"])
            .map(ToString::to_string)
            .unwrap_or_else(|| "Rejected".to_string());
        return (Some(msg), true);
    }

    if let Some(success) = result.get("success") {
        let exit_code = success.get("exitCode").and_then(|v| v.as_i64());
        let failed = exit_code.is_some_and(|c| c != 0);

        if let Some(out) = json_non_empty_str(
            success,
            &["interleavedOutput", "stdout", "output", "content", "text"],
        ) {
            return (
                Some(crate::driver::truncate_chars(out, MAX_ACTIVITY_OUTPUT_CHARS)),
                failed,
            );
        }
        if let Some(stderr) = json_non_empty_str(success, &["stderr"]) {
            return (
                Some(crate::driver::truncate_chars(
                    stderr,
                    MAX_ACTIVITY_OUTPUT_CHARS,
                )),
                failed,
            );
        }
        if let Some(total_lines) = json_u64(success, &["totalLines", "numLines", "lineCount"]) {
            return (Some(format!("{total_lines} lines")), failed);
        }
        if let Some(total_matches) = json_u64(success, &["totalMatches", "matchCount"]) {
            return (Some(format!("{total_matches} matches")), failed);
        }
        if let Some(files) = success.get("files").and_then(|v| v.as_array()) {
            return (Some(format!("{} files", files.len())), failed);
        }
        if let Some(code) = exit_code {
            return (Some(format!("exit {code}")), failed);
        }
        return (None, failed);
    }

    let compact = json_value_to_compact_string(result, MAX_ACTIVITY_OUTPUT_CHARS);
    (if compact.is_empty() { None } else { Some(compact) }, false)
}

pub struct CursorTranscriptParser;

impl TranscriptParser for CursorTranscriptParser {
    fn parse_token_usage(&self, path: &Path) -> Option<TokenUsage> {
        let mut usage = ClaudeTranscriptParser::parse_claude_like_usage(path).unwrap_or_default();
        let path_str = path.to_string_lossy();
        if let Some(db_path) = crate::cursor_store::store_db_path(&path_str, None)
            && let Some(ctx) = crate::cursor_store::load_context_usage_from_db(&db_path)
        {
            if ctx.used_tokens > 0 {
                usage.last_turn_input_tokens = ctx.used_tokens;
                usage.last_turn_cached_input_tokens = 0;
            }
            if ctx.window_limit > 0 {
                usage.context_window = Some(ctx.window_limit);
            }
            if usage.model.as_deref().is_none_or(str::is_empty)
                && let Some(model) = ctx.last_used_model
                && !model.is_empty()
            {
                usage.model = Some(model);
            }
        }
        usage.has_data().then_some(usage)
    }

    fn parse_token_usage_turns(&self, path: &Path, fallback_epoch_secs: f64) -> Vec<UsageTurn> {
        ClaudeTranscriptParser::parse_claude_like_turns(path, fallback_epoch_secs)
    }

    fn parse_transcript(&self, path: &Path) -> Option<TranscriptDocument> {
        let path_str = path.to_string_lossy();
        if let Some(store_msgs) = crate::cursor_store::load_messages_for_transcript(&path_str)
            && !store_msgs.is_empty()
        {
            let mut doc = TranscriptDocument {
                agent_id: "cursor".to_string(),
                ..Default::default()
            };
            let mut seq = 0usize;
            let mut turn_idx = 0usize;
            let mut active_turn_id: Option<String> = None;
            for msg in store_msgs {
                let role = msg.role.trim().to_ascii_lowercase();
                if role != "user" && role != "assistant" {
                    continue;
                }
                let raw_text = extract_cursor_store_text(&msg.content);
                let (text, attachments) = if role == "user" {
                    let attachments =
                        crate::prompt_helpers::extract_cursor_prompt_attachments(&raw_text);
                    if crate::prompt_helpers::is_internal_user_text(&raw_text)
                        && attachments.is_empty()
                    {
                        continue;
                    }
                    let cleaned = crate::prompt_helpers::strip_prompt_wrappers(&raw_text);
                    (cleaned, attachments)
                } else {
                    (raw_text.trim().to_string(), Vec::new())
                };
                if text.trim().is_empty() && attachments.is_empty() {
                    continue;
                }
                if role == "user" {
                    turn_idx += 1;
                    active_turn_id = Some(format!("cursor-turn-{turn_idx}"));
                }
                seq += 1;
                doc.messages.push(crate::ir::TranscriptMessage {
                    id: msg.id.unwrap_or_else(|| format!("cursor-db-{seq}")),
                    role,
                    text,
                    turn_id: active_turn_id.clone(),
                    timestamp_secs: None,
                    attachments,
                });
            }
            doc.usage = self.parse_token_usage(path);
            return Some(doc);
        }
        ClaudeTranscriptParser::parse_claude_like_transcript("cursor", path)
    }
}

fn extract_cursor_store_text(content: &serde_json::Value) -> String {
    match content {
        serde_json::Value::String(s) => s.clone(),
        serde_json::Value::Array(arr) => {
            let mut parts = Vec::new();
            for item in arr {
                let typ = item.get("type").and_then(|v| v.as_str()).unwrap_or("");
                if (typ == "text" || typ == "output_text" || typ == "input_text")
                    && let Some(t) = item.get("text").and_then(|v| v.as_str())
                    && !t.trim().is_empty()
                {
                    parts.push(t.to_string());
                }
            }
            parts.join("\n")
        }
        _ => String::new(),
    }
}
