use std::collections::HashMap;
use std::path::Path;

use rusqlite::{Connection, OpenFlags};

use crate::driver::{
    AgentDriver, StreamDecoder, StreamState, TranscriptParser, json_non_empty_str, json_u64,
    json_value_to_compact_string,
};
use crate::drivers::claude::ClaudeTranscriptParser;
use crate::ir::{
    CanonicalEvent, MAX_ACTIVITY_INPUT_CHARS, MAX_ACTIVITY_OUTPUT_CHARS, StreamFinishResult,
    TokenUsage, TranscriptDocument, TranscriptMessage, UsageTurn,
};
use crate::manifest::AgentDescriptor;

pub struct OpenCodeDriver {
    descriptor: AgentDescriptor,
    transcript_parser: OpenCodeTranscriptParser,
}

impl OpenCodeDriver {
    pub fn new(descriptor: AgentDescriptor) -> Self {
        Self {
            descriptor,
            transcript_parser: OpenCodeTranscriptParser,
        }
    }
}

impl AgentDriver for OpenCodeDriver {
    fn id(&self) -> &str {
        &self.descriptor.id
    }

    fn descriptor(&self) -> &AgentDescriptor {
        &self.descriptor
    }

    fn create_stream_decoder(&self) -> Box<dyn StreamDecoder> {
        Box::new(OpenCodeStreamDecoder::new())
    }

    fn transcript_parser(&self) -> Option<&dyn TranscriptParser> {
        Some(&self.transcript_parser)
    }
}

pub struct OpenCodeStreamDecoder {
    state: StreamState,
    part_texts: HashMap<String, String>,
    reasoning_parts: HashMap<String, String>,
}

impl OpenCodeStreamDecoder {
    pub fn new() -> Self {
        Self {
            state: StreamState::new("opencode"),
            part_texts: HashMap::new(),
            reasoning_parts: HashMap::new(),
        }
    }

    fn consume_json(&mut self, val: &serde_json::Value) -> Vec<CanonicalEvent> {
        let mut out = Vec::new();
        self.state.capture_session_id(
            json_non_empty_str(val, &["sessionID", "session_id"]),
            &mut out,
        );
        let typ = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
        match typ {
            "step_start" => {
                if let Some(part) = val.get("part")
                    && let Some(model) = json_non_empty_str(part, &["model"])
                {
                    self.state.usage.model = Some(model.to_string());
                }
            }
            "reasoning" | "thinking" => {
                let part = val.get("part").unwrap_or(val);
                if let Some(text) = json_non_empty_str(part, &["text", "reasoning", "thinking"]) {
                    let part_id = json_non_empty_str(part, &["id"])
                        .map(ToString::to_string)
                        .unwrap_or_else(|| self.state.next_activity_id("oc-thinking"));
                    let entry = self.reasoning_parts.entry(part_id.clone()).or_default();
                    if text.starts_with(entry.as_str()) {
                        *entry = text.to_string();
                    } else if !entry.ends_with(text) {
                        entry.push_str(text);
                    }
                    let full = entry.clone();
                    let finished = part
                        .get("time")
                        .and_then(|t| t.get("end"))
                        .is_some_and(|v| !v.is_null());
                    self.state.upsert_thinking(
                        part_id,
                        Some(full),
                        if finished { "completed" } else { "running" },
                        &mut out,
                    );
                    if !finished {
                        self.state.emit_status("Thinking…".to_string(), &mut out);
                    }
                }
            }
            "text" => {
                if let Some(part) = val.get("part") {
                    if part.get("type").and_then(|v| v.as_str()) == Some("reasoning") {
                        if let Some(text) = json_non_empty_str(part, &["text"]) {
                            let part_id = json_non_empty_str(part, &["id"])
                                .map(ToString::to_string)
                                .unwrap_or_else(|| self.state.next_activity_id("oc-thinking"));
                            self.state.upsert_thinking(
                                part_id,
                                Some(text.to_string()),
                                "completed",
                                &mut out,
                            );
                        }
                        return out;
                    }
                    if let Some(text) = part.get("text").and_then(|t| t.as_str())
                        && !text.is_empty()
                    {
                        let part_id = part
                            .get("id")
                            .and_then(|v| v.as_str())
                            .map(ToString::to_string)
                            .unwrap_or_else(|| format!("part#{}", self.part_texts.len()));
                        if let Some(prev) = self.part_texts.get(&part_id) {
                            if text.len() > prev.len() && text.starts_with(prev.as_str()) {
                                let suffix = &text[prev.len()..];
                                self.part_texts.insert(part_id, text.to_string());
                                self.state.append_delta(suffix, &mut out);
                            }
                        } else {
                            self.part_texts.insert(part_id, text.to_string());
                            if !self.state.accumulated.trim().is_empty() {
                                self.state.append_delta("\n\n", &mut out);
                            }
                            self.state.append_delta(text, &mut out);
                        }
                    }
                }
            }
            "todo.updated" => {
                if let Some(todos) = val
                    .get("todos")
                    .or_else(|| val.get("properties").and_then(|p| p.get("todos")))
                    .and_then(|v| v.as_array())
                {
                    let id = self.state.next_activity_id("oc-todo");
                    let payload = serde_json::json!({ "todos": todos }).to_string();
                    self.state.upsert_activity(
                        id,
                        Some("todowrite"),
                        Some(payload),
                        None,
                        "completed",
                        &mut out,
                    );
                }
            }
            "tool_use" => {
                if let Some(part) = val.get("part")
                    && let Some(tool) = part.get("tool").and_then(|t| t.as_str())
                {
                    let id = part
                        .get("callID")
                        .or_else(|| part.get("id"))
                        .and_then(|v| v.as_str())
                        .map(ToString::to_string)
                        .unwrap_or_else(|| self.state.next_activity_id("oc-tool"));
                    let state = part.get("state");
                    let input = state
                        .and_then(|s| s.get("input"))
                        .map(|v| json_value_to_compact_string(v, MAX_ACTIVITY_INPUT_CHARS));
                    let output = state
                        .and_then(|s| s.get("output"))
                        .map(|v| json_value_to_compact_string(v, MAX_ACTIVITY_OUTPUT_CHARS));
                    let raw_status = state
                        .and_then(|s| s.get("status"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("running");
                    let status = match raw_status {
                        "completed" => "completed",
                        "error" | "failed" => "failed",
                        _ => "running",
                    };
                    self.state
                        .upsert_activity(id, Some(tool), input, output, status, &mut out);
                    if status == "running" {
                        self.state.emit_status(format!("Running {tool}…"), &mut out);
                    }
                }
            }
            "step_finish" => {
                if let Some(part) = val.get("part") {
                    if let Some(model) = json_non_empty_str(part, &["model"]) {
                        self.state.usage.model = Some(model.to_string());
                    }
                    if let Some(tokens) = part.get("tokens") {
                        let prev = self.state.usage.clone();
                        let input = json_u64(tokens, &["input", "input_tokens"]).unwrap_or(0);
                        let output = json_u64(tokens, &["output", "output_tokens"]).unwrap_or(0);
                        let cache_read = tokens
                            .get("cache")
                            .and_then(|c| json_u64(c, &["read", "cache_read"]));
                        let cache_write = tokens
                            .get("cache")
                            .and_then(|c| json_u64(c, &["write", "cache_write"]))
                            .unwrap_or(0);
                        let reasoning = json_u64(tokens, &["reasoning"]).unwrap_or(0);
                        if input > 0 || output > 0 {
                            let step_in = input
                                .saturating_add(cache_read.unwrap_or(0))
                                .saturating_add(cache_write);
                            self.state.usage.input_tokens =
                                self.state.usage.input_tokens.saturating_add(step_in);
                            self.state.usage.output_tokens =
                                self.state.usage.output_tokens.saturating_add(output);
                            self.state.usage.cache_write_tokens =
                                self.state.usage.cache_write_tokens.saturating_add(cache_write);
                            self.state.usage.reasoning_tokens =
                                self.state.usage.reasoning_tokens.saturating_add(reasoning);
                            self.state.usage.call_count =
                                self.state.usage.call_count.saturating_add(1);
                            if step_in > 0 {
                                self.state.usage.last_turn_input_tokens = step_in;
                                self.state.usage.last_turn_cached_input_tokens =
                                    cache_read.unwrap_or(0);
                            }
                            if let Some(cr) = cache_read {
                                self.state.usage.cached_input_tokens =
                                    self.state.usage.cached_input_tokens.saturating_add(cr);
                                self.state.usage.reports_cache = true;
                            }
                            self.state.emit_usage_if_changed(&prev, &mut out);
                        }
                    }
                }
            }
            "error" => {
                if let Some(err) = val
                    .get("error")
                    .and_then(|e| e.get("message").or(Some(e)))
                    .or_else(|| val.get("message"))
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

impl Default for OpenCodeStreamDecoder {
    fn default() -> Self {
        Self::new()
    }
}

impl StreamDecoder for OpenCodeStreamDecoder {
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

pub struct OpenCodeTranscriptParser;

impl OpenCodeTranscriptParser {
    fn split_db_and_session(path: &Path) -> Option<(&str, &str)> {
        let raw = path.to_str()?;
        let (db, session_id) = raw.split_once('#')?;
        if db.is_empty() || session_id.is_empty() {
            return None;
        }
        Some((db, session_id))
    }

    fn merge_json(text: Option<&str>, usage: &mut TokenUsage) {
        let Some(text) = text else { return };
        let Ok(json) = serde_json::from_str::<serde_json::Value>(text) else {
            return;
        };
        let model = json_non_empty_str(&json, &["model"]);
        if let Some(tokens) = json.get("tokens") {
            let input = json_u64(tokens, &["input", "input_tokens"]).unwrap_or(0);
            let output = json_u64(tokens, &["output", "output_tokens"]).unwrap_or(0);
            let cache = tokens
                .get("cache")
                .and_then(|c| json_u64(c, &["read", "cache_read"]))
                .or_else(|| json_u64(tokens, &["cache", "cached"]));
            if input > 0 || output > 0 || cache.is_some() {
                usage.input_tokens = usage.input_tokens.saturating_add(input);
                usage.output_tokens = usage.output_tokens.saturating_add(output);
                if input > 0 {
                    usage.last_turn_input_tokens = input;
                    usage.last_turn_cached_input_tokens = cache.unwrap_or(0);
                }
                if let Some(c) = cache {
                    usage.cached_input_tokens = usage.cached_input_tokens.saturating_add(c);
                    usage.reports_cache = true;
                }
                usage.call_count = usage.call_count.saturating_add(1);
                if let Some(m) = model {
                    usage.model = Some(m.to_string());
                }
            }
        }
        ClaudeTranscriptParser::add_anthropic_usage(json.get("usage"), model, usage);
        if let Some(m) = model {
            usage.model = Some(m.to_string());
        }
    }
}

impl TranscriptParser for OpenCodeTranscriptParser {
    fn parse_token_usage(&self, path: &Path) -> Option<TokenUsage> {
        let (db_path, session_id) = Self::split_db_and_session(path)?;
        let conn = Connection::open_with_flags(
            db_path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
        .ok()?;
        let mut stmt = conn
            .prepare(
                "SELECT m.data, p.data \
                 FROM part p \
                 JOIN message m ON m.id = p.message_id \
                 WHERE p.session_id = ?1 \
                 ORDER BY p.time_created ASC \
                 LIMIT 800",
            )
            .ok()?;
        let mut rows = stmt.query([session_id]).ok()?;
        let mut usage = TokenUsage::default();
        while let Ok(Some(row)) = rows.next() {
            let m_data: Option<String> = row.get(0).ok();
            let p_data: Option<String> = row.get(1).ok();
            Self::merge_json(m_data.as_deref(), &mut usage);
            Self::merge_json(p_data.as_deref(), &mut usage);
        }
        usage.has_data().then_some(usage)
    }

    fn parse_token_usage_turns(&self, path: &Path, fallback_epoch_secs: f64) -> Vec<UsageTurn> {
        let Some((db_path, session_id)) = Self::split_db_and_session(path) else {
            return Vec::new();
        };
        let Ok(conn) = Connection::open_with_flags(
            db_path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        ) else {
            return Vec::new();
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT m.data, p.data, p.time_created \
             FROM part p \
             JOIN message m ON m.id = p.message_id \
             WHERE p.session_id = ?1 \
             ORDER BY p.time_created ASC \
             LIMIT 800",
        ) else {
            return Vec::new();
        };
        let Ok(mut rows) = stmt.query([session_id]) else {
            return Vec::new();
        };
        let mut turns = Vec::new();
        while let Ok(Some(row)) = rows.next() {
            let m_data: Option<String> = row.get(0).ok();
            let p_data: Option<String> = row.get(1).ok();
            let epoch_raw: i64 = row.get(2).unwrap_or(0);
            let mut usage = TokenUsage::default();
            Self::merge_json(m_data.as_deref(), &mut usage);
            Self::merge_json(p_data.as_deref(), &mut usage);
            if !usage.has_data() {
                continue;
            }
            let ts = if epoch_raw > 1_000_000_000_000 {
                epoch_raw as f64 / 1000.0
            } else if epoch_raw > 1_000_000_000 {
                epoch_raw as f64
            } else {
                fallback_epoch_secs
            };
            turns.push(UsageTurn {
                timestamp_secs: ts,
                model: usage.model,
                input_tokens: usage.input_tokens,
                output_tokens: usage.output_tokens,
                cache_read_tokens: usage.cached_input_tokens,
                cache_write_tokens: usage.cache_write_tokens,
                call_count: usage.call_count.max(1),
                reports_cache: usage.reports_cache,
            });
        }
        turns
    }

    fn parse_transcript(&self, path: &Path) -> Option<TranscriptDocument> {
        let (db_path, session_id) = Self::split_db_and_session(path)?;
        let conn = Connection::open_with_flags(
            db_path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
        .ok()?;
        let mut stmt = conn
            .prepare(
                "SELECT p.message_id, m.data, p.data, p.time_created \
                 FROM part p \
                 JOIN message m ON m.id = p.message_id \
                 WHERE p.session_id = ?1 \
                 ORDER BY p.time_created ASC \
                 LIMIT 800",
            )
            .ok()?;
        let mut rows = stmt.query([session_id]).ok()?;
        let mut doc = TranscriptDocument {
            agent_id: "opencode".to_string(),
            session_id: Some(session_id.to_string()),
            ..Default::default()
        };

        struct OpenCodeDraft {
            message_id: String,
            role: String,
            timestamp_secs: Option<f64>,
            text_parts: Vec<String>,
            attachments: Vec<crate::ir::TranscriptAttachment>,
            seen_keys: std::collections::HashSet<String>,
        }

        let mut drafts: Vec<OpenCodeDraft> = Vec::new();
        let mut index_by_msg_id: HashMap<String, usize> = HashMap::new();

        while let Ok(Some(row)) = rows.next() {
            let message_id: String = row.get(0).unwrap_or_default();
            let m_data: String = row.get(1).unwrap_or_default();
            let p_data: String = row.get(2).unwrap_or_default();
            let epoch_ms: i64 = row.get(3).unwrap_or(0);
            if message_id.is_empty() {
                continue;
            }
            let m_json = serde_json::from_str::<serde_json::Value>(&m_data).ok();
            let p_json = serde_json::from_str::<serde_json::Value>(&p_data).ok();
            if doc.model.is_none()
                && let Some(ref mj) = m_json
                && let Some(m) = json_non_empty_str(mj, &["model", "modelID"])
            {
                doc.model = Some(m.to_string());
            }
            let role = m_json
                .as_ref()
                .and_then(|m| json_non_empty_str(m, &["role"]))
                .unwrap_or("");
            if role != "user" && role != "assistant" {
                continue;
            }
            let Some(pj) = p_json else { continue };
            let part_type = pj
                .get("type")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            let ts = if epoch_ms > 1_000_000_000_000 {
                Some(epoch_ms as f64 / 1000.0)
            } else if epoch_ms > 1_000_000_000 {
                Some(epoch_ms as f64)
            } else {
                None
            };

            let ensure_draft = |drafts: &mut Vec<OpenCodeDraft>,
                                index_by_msg_id: &mut HashMap<String, usize>|
             -> usize {
                if let Some(&idx) = index_by_msg_id.get(&message_id) {
                    return idx;
                }
                let idx = drafts.len();
                drafts.push(OpenCodeDraft {
                    message_id: message_id.clone(),
                    role: role.to_string(),
                    timestamp_secs: ts,
                    text_parts: Vec::new(),
                    attachments: Vec::new(),
                    seen_keys: std::collections::HashSet::new(),
                });
                index_by_msg_id.insert(message_id.clone(), idx);
                idx
            };

            if part_type == "text" {
                if let Some(text) = json_non_empty_str(&pj, &["text"]) {
                    let idx = ensure_draft(&mut drafts, &mut index_by_msg_id);
                    drafts[idx].text_parts.push(text.to_string());
                }
            } else if role == "user"
                && (part_type == "file" || part_type == "image" || part_type == "video")
            {
                let mime = json_non_empty_str(&pj, &["mime", "mimeType", "media_type"])
                    .map(|s| s.to_ascii_lowercase());
                let Some(raw_ref) = json_non_empty_str(&pj, &["url", "path", "uri"]) else {
                    continue;
                };
                if let Some(att) = parse_opencode_attachment(raw_ref, mime.as_deref()) {
                    let idx = ensure_draft(&mut drafts, &mut index_by_msg_id);
                    let draft = &mut drafts[idx];
                    if draft.attachments.len() >= crate::prompt_helpers::MAX_TRANSCRIPT_ATTACHMENTS
                    {
                        continue;
                    }
                    let dedup_key = att
                        .path
                        .clone()
                        .unwrap_or_else(|| format!("embedded:{}:{}", att.mime_type.as_deref().unwrap_or(""), att.data_base64.as_ref().map_or(0, String::len)));
                    if draft.seen_keys.insert(dedup_key) {
                        let ordinal = (draft.attachments.len() + 1) as u32;
                        let mut stamped = att;
                        stamped.ordinal = ordinal;
                        draft.attachments.push(stamped);
                    }
                }
            }
        }

        for draft in drafts {
            let text = draft.text_parts.join("\n");
            if text.trim().is_empty() && draft.attachments.is_empty() {
                continue;
            }
            doc.messages.push(TranscriptMessage {
                id: draft.message_id.clone(),
                role: draft.role,
                text,
                turn_id: Some(draft.message_id),
                timestamp_secs: draft.timestamp_secs,
                attachments: draft.attachments,
            });
        }
        doc.usage = self.parse_token_usage(path);
        Some(doc)
    }
}

fn parse_opencode_attachment(
    raw_ref: &str,
    mime_type: Option<&str>,
) -> Option<crate::ir::TranscriptAttachment> {
    let trimmed = raw_ref.trim();
    if trimmed.starts_with("data:") {
        return crate::prompt_helpers::parse_data_uri_image_attachment(trimmed, 1);
    }
    let norm_path = crate::prompt_helpers::normalize_local_file_path(trimmed, None)?;
    let ext = Path::new(&norm_path)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("");
    let is_video = mime_type.is_some_and(|m| m.starts_with("video/"))
        || crate::prompt_helpers::is_video_extension(ext);
    let is_image = mime_type.is_some_and(|m| m.starts_with("image/"))
        || (!is_video && crate::prompt_helpers::is_image_extension(ext));
    if !is_video && !is_image {
        return None;
    }
    Some(crate::ir::TranscriptAttachment {
        ordinal: 1,
        kind: "file".to_string(),
        media_kind: if is_video {
            "video".to_string()
        } else {
            "image".to_string()
        },
        path: Some(norm_path),
        mime_type: mime_type.map(ToString::to_string),
        data_base64: None,
    })
}
