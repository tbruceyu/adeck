use std::fs;
use std::path::Path;

use crate::driver::{
    AgentDriver, StreamDecoder, StreamState, TranscriptParser, json_non_empty_str, json_u64,
    json_value_to_compact_string, parse_timestamp_secs,
};
use crate::ir::{
    CanonicalEvent, MAX_ACTIVITY_INPUT_CHARS, MAX_ACTIVITY_OUTPUT_CHARS, StreamFinishResult,
    TokenUsage, TranscriptDocument, TranscriptMessage, UsageTurn,
};
use crate::manifest::AgentDescriptor;

pub struct GeminiDriver {
    descriptor: AgentDescriptor,
    transcript_parser: GeminiTranscriptParser,
}

impl GeminiDriver {
    pub fn new(descriptor: AgentDescriptor) -> Self {
        Self {
            descriptor,
            transcript_parser: GeminiTranscriptParser,
        }
    }
}

impl AgentDriver for GeminiDriver {
    fn id(&self) -> &str {
        &self.descriptor.id
    }

    fn descriptor(&self) -> &AgentDescriptor {
        &self.descriptor
    }

    fn create_stream_decoder(&self) -> Box<dyn StreamDecoder> {
        Box::new(GeminiStreamDecoder::new())
    }

    fn transcript_parser(&self) -> Option<&dyn TranscriptParser> {
        Some(&self.transcript_parser)
    }
}

pub struct GeminiStreamDecoder {
    state: StreamState,
    streamed_delta: bool,
    active_thinking_id: Option<String>,
    active_thinking_buf: String,
}

impl GeminiStreamDecoder {
    pub fn new() -> Self {
        Self {
            state: StreamState::new("gemini"),
            streamed_delta: false,
            active_thinking_id: None,
            active_thinking_buf: String::new(),
        }
    }

    fn flush_thinking(&mut self, out: &mut Vec<CanonicalEvent>) {
        if let Some(tid) = self.active_thinking_id.take() {
            let text = std::mem::take(&mut self.active_thinking_buf);
            if !text.trim().is_empty() {
                self.state
                    .upsert_thinking(tid, Some(text), "completed", out);
            }
        }
    }

    fn append_thinking(&mut self, text: &str, is_delta: bool, out: &mut Vec<CanonicalEvent>) {
        if text.is_empty() {
            return;
        }
        let id = self
            .active_thinking_id
            .get_or_insert_with(|| self.state.next_activity_id("gemini-thinking"))
            .clone();
        if is_delta {
            if self.active_thinking_buf.len() < MAX_ACTIVITY_INPUT_CHARS * 4 {
                self.active_thinking_buf.push_str(text);
            }
            self.state.upsert_thinking(
                id,
                Some(self.active_thinking_buf.clone()),
                "running",
                out,
            );
            self.state.emit_status("Thinking…".to_string(), out);
        } else {
            self.active_thinking_id = None;
            self.active_thinking_buf.clear();
            self.state
                .upsert_thinking(id, Some(text.to_string()), "completed", out);
            self.state.emit_status("Thinking…".to_string(), out);
        }
    }

    fn consume_json(&mut self, val: &serde_json::Value) -> Vec<CanonicalEvent> {
        let mut out = Vec::new();
        self.state.capture_session_id(
            json_non_empty_str(val, &["session_id", "sessionId"]),
            &mut out,
        );
        if let Some(model) = json_non_empty_str(val, &["model"]) {
            self.state.usage.model = Some(model.to_string());
        }
        let typ = val.get("type").and_then(|v| v.as_str()).unwrap_or("");

        match typ {
            "init" | "system" => {}
            "thought" | "thinking" | "reasoning" => {
                let is_delta = val.get("delta").and_then(|v| v.as_bool()).unwrap_or(false);
                if let Some(text) = json_non_empty_str(val, &["content", "thought", "thinking", "text"]) {
                    self.append_thinking(text, is_delta, &mut out);
                }
            }
            "message" => {
                let role = val.get("role").and_then(|v| v.as_str()).unwrap_or("");
                let is_delta = val.get("delta").and_then(|v| v.as_bool()).unwrap_or(false);
                let is_thought = val.get("thought").and_then(|v| v.as_bool()).unwrap_or(false)
                    || role.eq_ignore_ascii_case("thought")
                    || role.eq_ignore_ascii_case("thinking");

                if is_thought {
                    if let Some(content) = val.get("content").and_then(|v| v.as_str()) {
                        self.append_thinking(content, is_delta, &mut out);
                    }
                } else if role == "assistant" || role == "model" || (role.is_empty() && is_delta) {
                    if let Some(content) = val.get("content").and_then(|v| v.as_str())
                        && !content.is_empty()
                    {
                        self.flush_thinking(&mut out);
                        if is_delta {
                            self.streamed_delta = true;
                            self.state.append_delta(content, &mut out);
                        } else if !self.streamed_delta {
                            if !self.state.accumulated.trim().is_empty() {
                                self.state.append_delta("\n\n", &mut out);
                            }
                            self.state.append_delta(content, &mut out);
                        } else if content.len() > self.state.accumulated.len()
                            && content.starts_with(self.state.accumulated.as_str())
                        {
                            let suffix = content[self.state.accumulated.len()..].to_string();
                            self.state.append_delta(&suffix, &mut out);
                        }
                    } else if let Some(parts) = val.get("content").and_then(|v| v.as_array()) {
                        for part in parts {
                            if part.get("thought").and_then(|v| v.as_bool()) == Some(true)
                                || part.get("type").and_then(|v| v.as_str()) == Some("thinking")
                            {
                                if let Some(t) = json_non_empty_str(part, &["text", "thinking"]) {
                                    self.append_thinking(t, is_delta, &mut out);
                                }
                            } else if let Some(t) = part.get("text").and_then(|v| v.as_str())
                                && !t.is_empty()
                            {
                                self.flush_thinking(&mut out);
                                self.state.append_delta(t, &mut out);
                            }
                        }
                    }
                }
            }
            "tool_use" => {
                self.flush_thinking(&mut out);
                let name = val
                    .get("tool_name")
                    .or_else(|| val.get("name"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("tool");
                let id = val
                    .get("tool_id")
                    .or_else(|| val.get("id"))
                    .and_then(|v| v.as_str())
                    .map(ToString::to_string)
                    .unwrap_or_else(|| self.state.next_activity_id("gemini-tool"));
                let input = val
                    .get("parameters")
                    .or_else(|| val.get("input"))
                    .map(|v| json_value_to_compact_string(v, MAX_ACTIVITY_INPUT_CHARS));
                self.state
                    .upsert_activity(id, Some(name), input, None, "running", &mut out);
                self.state.emit_status(format!("Running {name}…"), &mut out);
            }
            "tool_result" => {
                if let Some(id) = val
                    .get("tool_id")
                    .or_else(|| val.get("id"))
                    .and_then(|v| v.as_str())
                {
                    let output = val
                        .get("output")
                        .or_else(|| val.get("result"))
                        .map(|v| json_value_to_compact_string(v, MAX_ACTIVITY_OUTPUT_CHARS));
                    let status_str = val
                        .get("status")
                        .and_then(|v| v.as_str())
                        .unwrap_or("success");
                    let status = if status_str.eq_ignore_ascii_case("error")
                        || status_str.eq_ignore_ascii_case("failed")
                    {
                        "failed"
                    } else {
                        "completed"
                    };
                    self.state
                        .upsert_activity(id.to_string(), None, None, output, status, &mut out);
                }
            }
            "result" => {
                self.flush_thinking(&mut out);
                if let Some(stats) = val
                    .get("stats")
                    .or_else(|| val.get("usageMetadata"))
                    .or_else(|| val.get("usage"))
                {
                    let prev = self.state.usage.clone();
                    let input = json_u64(
                        stats,
                        &["input_tokens", "promptTokenCount", "total_tokens"],
                    )
                    .unwrap_or(0);
                    let output =
                        json_u64(stats, &["output_tokens", "candidatesTokenCount"]).unwrap_or(0);
                    let cached = json_u64(stats, &["cached", "cachedContentTokenCount"]);
                    if input > 0 || output > 0 {
                        self.state.usage.input_tokens = input;
                        self.state.usage.output_tokens = output;
                        if let Some(c) = cached {
                            self.state.usage.cached_input_tokens = c;
                            self.state.usage.reports_cache = true;
                        }
                        self.state.emit_usage_if_changed(&prev, &mut out);
                    }
                }
                if let Some(err) = val
                    .get("error")
                    .and_then(|e| e.get("message").or(Some(e)))
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
                {
                    self.state.emit_error(err.to_string(), &mut out);
                }
                if let Some(res) = val
                    .get("response")
                    .or_else(|| val.get("result"))
                    .and_then(|v| v.as_str())
                    && !res.trim().is_empty()
                    && self.state.accumulated.trim().is_empty()
                {
                    self.state.append_delta(res.trim(), &mut out);
                }
            }
            "error" => {
                if let Some(err) = val
                    .get("message")
                    .or_else(|| val.get("error"))
                    .and_then(|v| v.as_str())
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

impl Default for GeminiStreamDecoder {
    fn default() -> Self {
        Self::new()
    }
}

impl StreamDecoder for GeminiStreamDecoder {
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
        let mut ignored = Vec::new();
        self.flush_thinking(&mut ignored);
        self.state.finish(stderr)
    }
}

pub struct GeminiTranscriptParser;

impl GeminiTranscriptParser {
    fn add_gemini_usage(raw: Option<&serde_json::Value>, usage: &mut TokenUsage) {
        let Some(raw) = raw else { return };
        let input =
            json_u64(raw, &["promptTokenCount", "prompt_token_count", "input_tokens"]).unwrap_or(0);
        let output = json_u64(
            raw,
            &[
                "candidatesTokenCount",
                "candidates_token_count",
                "output_tokens",
            ],
        )
        .unwrap_or(0);
        let cached = json_u64(raw, &["cachedContentTokenCount", "cached_content_token_count"]);
        if input == 0 && output == 0 && cached.is_none() {
            return;
        }
        usage.input_tokens = usage.input_tokens.saturating_add(input);
        usage.output_tokens = usage.output_tokens.saturating_add(output);
        if input > 0 {
            usage.last_turn_input_tokens = input;
            usage.last_turn_cached_input_tokens = cached.unwrap_or(0);
        }
        if let Some(c) = cached {
            usage.cached_input_tokens = usage.cached_input_tokens.saturating_add(c);
            usage.reports_cache = true;
        }
        usage.call_count = usage.call_count.saturating_add(1);
    }
}

impl TranscriptParser for GeminiTranscriptParser {
    fn parse_token_usage(&self, path: &Path) -> Option<TokenUsage> {
        let bytes = fs::read(path).ok()?;
        let json: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
        let mut usage = TokenUsage::default();
        if let Some(messages) = json.get("messages").and_then(|v| v.as_array()) {
            for message in messages {
                Self::add_gemini_usage(
                    message.get("usageMetadata").or_else(|| message.get("usage")),
                    &mut usage,
                );
                if let Some(model) = json_non_empty_str(message, &["model"]) {
                    usage.model = Some(model.to_string());
                }
            }
        }
        Self::add_gemini_usage(
            json.get("usageMetadata").or_else(|| json.get("usage")),
            &mut usage,
        );
        if let Some(model) = json_non_empty_str(&json, &["model"]) {
            usage.model = Some(model.to_string());
        }
        usage.has_data().then_some(usage)
    }

    fn parse_token_usage_turns(&self, path: &Path, fallback_epoch_secs: f64) -> Vec<UsageTurn> {
        let Ok(bytes) = fs::read(path) else {
            return Vec::new();
        };
        let Ok(json) = serde_json::from_slice::<serde_json::Value>(&bytes) else {
            return Vec::new();
        };
        let session_model = json_non_empty_str(&json, &["model"]).map(ToString::to_string);
        let mut turns = Vec::new();
        if let Some(messages) = json.get("messages").and_then(|v| v.as_array()) {
            for message in messages {
                let mut usage = TokenUsage::default();
                Self::add_gemini_usage(
                    message.get("usageMetadata").or_else(|| message.get("usage")),
                    &mut usage,
                );
                if !usage.has_data() {
                    continue;
                }
                let ts = parse_timestamp_secs(message.get("timestamp")).unwrap_or(fallback_epoch_secs);
                let model = json_non_empty_str(message, &["model"])
                    .map(ToString::to_string)
                    .or_else(|| session_model.clone());
                turns.push(UsageTurn {
                    timestamp_secs: ts,
                    model,
                    input_tokens: usage.input_tokens,
                    output_tokens: usage.output_tokens,
                    cache_read_tokens: usage.cached_input_tokens,
                    cache_write_tokens: 0,
                    call_count: 1,
                    reports_cache: usage.reports_cache,
                });
            }
        }
        if turns.is_empty() {
            let mut usage = TokenUsage::default();
            Self::add_gemini_usage(
                json.get("usageMetadata").or_else(|| json.get("usage")),
                &mut usage,
            );
            if usage.has_data() {
                turns.push(UsageTurn {
                    timestamp_secs: parse_timestamp_secs(json.get("timestamp"))
                        .unwrap_or(fallback_epoch_secs),
                    model: session_model,
                    input_tokens: usage.input_tokens,
                    output_tokens: usage.output_tokens,
                    cache_read_tokens: usage.cached_input_tokens,
                    cache_write_tokens: 0,
                    call_count: 1,
                    reports_cache: usage.reports_cache,
                });
            }
        }
        turns
    }

    fn parse_transcript(&self, path: &Path) -> Option<TranscriptDocument> {
        let bytes = fs::read(path).ok()?;
        let json: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
        let mut doc = TranscriptDocument {
            agent_id: "gemini".to_string(),
            session_id: json_non_empty_str(&json, &["sessionId", "session_id"])
                .map(ToString::to_string),
            model: json_non_empty_str(&json, &["model"]).map(ToString::to_string),
            ..Default::default()
        };
        if let Some(messages) = json.get("messages").and_then(|v| v.as_array()) {
            let mut active_turn_id: Option<String> = None;
            for (idx, msg) in messages.iter().enumerate() {
                let role = json_non_empty_str(msg, &["type", "role"]).unwrap_or("assistant");
                let text = match msg.get("content") {
                    Some(serde_json::Value::String(s)) => s.clone(),
                    Some(serde_json::Value::Array(arr)) => arr
                        .iter()
                        .filter_map(|p| p.get("text").and_then(|v| v.as_str()))
                        .collect::<Vec<_>>()
                        .join("\n"),
                    _ => String::new(),
                };
                let is_user = role.eq_ignore_ascii_case("user");
                let attachments = if is_user {
                    extract_gemini_attachments(msg)
                } else {
                    Vec::new()
                };
                if text.trim().is_empty() && attachments.is_empty() {
                    continue;
                }
                let msg_id = json_non_empty_str(msg, &["id"])
                    .map(ToString::to_string)
                    .unwrap_or_else(|| format!("gemini-{idx}"));
                if is_user {
                    active_turn_id = Some(msg_id.clone());
                }
                doc.messages.push(TranscriptMessage {
                    id: msg_id,
                    role: if is_user {
                        "user".to_string()
                    } else {
                        "assistant".to_string()
                    },
                    text,
                    turn_id: active_turn_id.clone(),
                    timestamp_secs: parse_timestamp_secs(msg.get("timestamp")),
                    attachments,
                });
            }
        }
        doc.usage = self.parse_token_usage(path);
        Some(doc)
    }
}

fn push_gemini_file_attachment(
    out: &mut Vec<crate::ir::TranscriptAttachment>,
    seen: &mut std::collections::HashSet<String>,
    raw_path: &str,
    mime: Option<&str>,
) {
    if out.len() >= crate::prompt_helpers::MAX_TRANSCRIPT_ATTACHMENTS {
        return;
    }
    let Some(norm_path) = crate::prompt_helpers::normalize_local_file_path(raw_path, None) else {
        return;
    };
    let lower_mime = mime.map(|m| m.trim().to_ascii_lowercase());
    let ext = Path::new(&norm_path)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("");
    let is_video = lower_mime
        .as_deref()
        .is_some_and(|m| m.starts_with("video/"))
        || crate::prompt_helpers::is_video_extension(ext);
    let is_image = lower_mime
        .as_deref()
        .is_some_and(|m| m.starts_with("image/"))
        || (!is_video && crate::prompt_helpers::is_image_extension(ext));
    if !is_video && !is_image {
        return;
    }
    if !seen.insert(format!("file:{norm_path}")) {
        return;
    }
    out.push(crate::ir::TranscriptAttachment {
        ordinal: (out.len() + 1) as u32,
        kind: "file".to_string(),
        media_kind: if is_video {
            "video".to_string()
        } else {
            "image".to_string()
        },
        path: Some(norm_path),
        mime_type: lower_mime,
        data_base64: None,
    });
}

fn extract_gemini_attachments(msg: &serde_json::Value) -> Vec<crate::ir::TranscriptAttachment> {
    let mut out: Vec<crate::ir::TranscriptAttachment> = Vec::new();
    let mut seen: std::collections::HashSet<String> = std::collections::HashSet::new();
    let mut retained_b64_chars = 0usize;

    for key in ["media", "attachments"] {
        if let Some(list) = msg.get(key).and_then(|v| v.as_array()) {
            for item in list {
                let mime = json_non_empty_str(item, &["mime_type", "mimeType"]);
                if let Some(uri) = json_non_empty_str(item, &["uri", "path", "fileUri"]) {
                    push_gemini_file_attachment(&mut out, &mut seen, uri, mime);
                }
            }
        }
    }

    if let Some(parts) = msg.get("content").and_then(|v| v.as_array()) {
        for part in parts {
            if out.len() >= crate::prompt_helpers::MAX_TRANSCRIPT_ATTACHMENTS {
                break;
            }
            if let Some(file_data) = part.get("fileData")
                && let Some(uri) = json_non_empty_str(file_data, &["fileUri", "uri"])
            {
                let mime = json_non_empty_str(file_data, &["mimeType", "mime_type"]);
                push_gemini_file_attachment(&mut out, &mut seen, uri, mime);
            } else if let Some(inline_data) = part.get("inlineData")
                && let Some(mime) = json_non_empty_str(inline_data, &["mimeType", "mime_type"])
                && mime.to_ascii_lowercase().starts_with("image/")
                && let Some(encoded) = json_non_empty_str(inline_data, &["data"])
            {
                let cleaned: String = encoded.chars().filter(|c| !c.is_whitespace()).collect();
                if !cleaned.is_empty()
                    && retained_b64_chars.saturating_add(cleaned.len())
                        <= crate::prompt_helpers::MAX_EMBEDDED_BASE64_CHARS_PER_MESSAGE
                {
                    let dedup_key = format!("inline:{}:{}", mime.to_ascii_lowercase(), cleaned.len());
                    if seen.insert(dedup_key) {
                        retained_b64_chars = retained_b64_chars.saturating_add(cleaned.len());
                        out.push(crate::ir::TranscriptAttachment {
                            ordinal: (out.len() + 1) as u32,
                            kind: "embedded".to_string(),
                            media_kind: "image".to_string(),
                            path: None,
                            mime_type: Some(mime.to_ascii_lowercase()),
                            data_base64: Some(cleaned),
                        });
                    }
                }
            } else if let Some(uri) = json_non_empty_str(part, &["uri", "path"]) {
                let mime = json_non_empty_str(part, &["mime_type", "mimeType"]);
                push_gemini_file_attachment(&mut out, &mut seen, uri, mime);
            }
        }
    }

    out
}
