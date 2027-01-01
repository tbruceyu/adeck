//! Agent Client Protocol (ACP) JSON-RPC 2.0 wire helpers and `AgentDriver`.
//!
//! ACP standardizes Client <-> Coding Agent communication over newline-delimited
//! JSON-RPC 2.0 on stdio (`initialize`, `session/new`, `session/load`,
//! `session/prompt`, `session/cancel`, `session/update`, `session/request_permission`,
//! `fs/read_text_file`, `fs/write_text_file`).

use serde_json::{Value, json};

use crate::driver::{AgentDriver, StreamDecoder, StreamState};
use crate::ir::{CanonicalEvent, StreamFinishResult};
use crate::manifest::AgentDescriptor;

pub const ACP_PROTOCOL_VERSION: u32 = 1;

#[derive(Debug, Clone, PartialEq)]
pub struct AcpRpcError {
    pub code: i64,
    pub message: String,
    pub data: Option<Value>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum AcpIncomingMessage {
    Response {
        id: Value,
        result: Option<Value>,
        error: Option<AcpRpcError>,
    },
    SessionUpdate {
        session_id: String,
        update: Value,
    },
    ServerRequest {
        id: Value,
        method: String,
        params: Value,
    },
    OtherNotification {
        method: String,
        params: Value,
    },
}

pub fn build_initialize_request(id: u64, client_name: &str, client_version: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "initialize",
        "params": {
            "protocolVersion": ACP_PROTOCOL_VERSION,
            "clientCapabilities": {
                "fs": {
                    "readTextFile": true,
                    "writeTextFile": true
                }
            },
            "clientInfo": {
                "name": client_name,
                "version": client_version
            }
        }
    })
}

pub fn build_session_new_request(id: u64, cwd: &str, mcp_servers: &[Value]) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "session/new",
        "params": {
            "cwd": cwd,
            "mcpServers": mcp_servers
        }
    })
}

pub fn build_session_load_request(
    id: u64,
    session_id: &str,
    cwd: &str,
    mcp_servers: &[Value],
) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "session/load",
        "params": {
            "sessionId": session_id,
            "cwd": cwd,
            "mcpServers": mcp_servers
        }
    })
}

pub fn build_session_prompt_request(id: u64, session_id: &str, prompt: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "session/prompt",
        "params": {
            "sessionId": session_id,
            "prompt": [
                {
                    "type": "text",
                    "text": prompt
                }
            ]
        }
    })
}

pub fn build_session_cancel_notification(session_id: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "method": "session/cancel",
        "params": {
            "sessionId": session_id
        }
    })
}

pub fn build_permission_selected_response(id: &Value, option_id: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": {
            "outcome": {
                "outcome": "selected",
                "optionId": option_id
            }
        }
    })
}

pub fn build_permission_cancelled_response(id: &Value) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": {
            "outcome": {
                "outcome": "cancelled"
            }
        }
    })
}

pub fn build_fs_read_result(id: &Value, content: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": {
            "content": content
        }
    })
}

pub fn build_fs_write_result(id: &Value) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": null
    })
}

pub fn build_rpc_error_response(id: &Value, code: i64, message: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {
            "code": code,
            "message": message
        }
    })
}

/// Parses one newline-delimited JSON-RPC 2.0 frame emitted by an ACP agent.
pub fn parse_acp_incoming_line(line: &str) -> Option<AcpIncomingMessage> {
    let trimmed = line.trim();
    if trimmed.is_empty() || !trimmed.starts_with('{') {
        return None;
    }
    let val: Value = serde_json::from_str(trimmed).ok()?;
    let obj = val.as_object()?;

    if let Some(method) = obj.get("method").and_then(Value::as_str) {
        let params = obj.get("params").cloned().unwrap_or(Value::Null);
        if let Some(id) = obj.get("id").filter(|v| !v.is_null()) {
            return Some(AcpIncomingMessage::ServerRequest {
                id: id.clone(),
                method: method.to_string(),
                params,
            });
        }
        if method == "session/update" {
            let session_id = params
                .get("sessionId")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let update = params.get("update").cloned().unwrap_or(Value::Null);
            return Some(AcpIncomingMessage::SessionUpdate { session_id, update });
        }
        return Some(AcpIncomingMessage::OtherNotification {
            method: method.to_string(),
            params,
        });
    }

    if let Some(id) = obj.get("id") {
        let error = obj.get("error").and_then(|e| {
            let eo = e.as_object()?;
            Some(AcpRpcError {
                code: eo.get("code").and_then(Value::as_i64).unwrap_or(-32000),
                message: eo
                    .get("message")
                    .and_then(Value::as_str)
                    .unwrap_or("ACP error")
                    .to_string(),
                data: eo.get("data").cloned(),
            })
        });
        let result = obj.get("result").cloned();
        return Some(AcpIncomingMessage::Response {
            id: id.clone(),
            result,
            error,
        });
    }

    None
}

pub struct AcpDriver {
    desc: AgentDescriptor,
}

impl AcpDriver {
    pub fn new(desc: AgentDescriptor) -> Self {
        Self { desc }
    }
}

impl AgentDriver for AcpDriver {
    fn id(&self) -> &str {
        &self.desc.id
    }

    fn descriptor(&self) -> &AgentDescriptor {
        &self.desc
    }

    fn create_stream_decoder(&self) -> Box<dyn StreamDecoder> {
        Box::new(AcpStreamDecoder::new())
    }
}

/// Incremental decoder translating ACP JSON-RPC notifications/responses into
/// Adeck's canonical `CanonicalEvent` stream (`Delta`, `Thinking`, `Activity`,
/// `SessionId`, `Status`, `Usage`, `Error`).
pub struct AcpStreamDecoder {
    state: StreamState,
    thinking_buf: String,
    thinking_id: Option<String>,
}

impl Default for AcpStreamDecoder {
    fn default() -> Self {
        Self::new()
    }
}

impl AcpStreamDecoder {
    pub fn new() -> Self {
        Self {
            state: StreamState::new("acp"),
            thinking_buf: String::new(),
            thinking_id: None,
        }
    }

    fn finalize_active_thinking(&mut self, out: &mut Vec<CanonicalEvent>) {
        if let Some(id) = self.thinking_id.take() {
            let text = std::mem::take(&mut self.thinking_buf);
            self.state
                .upsert_thinking(id, (!text.is_empty()).then_some(text), "completed", out);
        }
    }

    pub fn push_update(&mut self, session_id: &str, update: &Value) -> Vec<CanonicalEvent> {
        let mut out = Vec::new();
        if !session_id.is_empty() {
            self.state.capture_session_id(Some(session_id), &mut out);
        }
        let kind = update
            .get("sessionUpdate")
            .or_else(|| update.get("type"))
            .and_then(Value::as_str)
            .unwrap_or("");

        match kind {
            "agent_message_chunk" => {
                if let Some(text) = extract_content_text(update)
                    && !text.is_empty()
                {
                    self.finalize_active_thinking(&mut out);
                    self.state.append_delta(&text, &mut out);
                }
            }
            "agent_thought_chunk" => {
                if let Some(text) = extract_content_text(update)
                    && !text.is_empty()
                {
                    let id = self
                        .thinking_id
                        .get_or_insert_with(|| self.state.next_activity_id("acp-think"))
                        .clone();
                    self.thinking_buf.push_str(&text);
                    self.state
                        .upsert_thinking(id, Some(self.thinking_buf.clone()), "running", &mut out);
                }
            }
            "tool_call" | "tool_call_update" => {
                self.finalize_active_thinking(&mut out);
                let tool_id = update
                    .get("toolCallId")
                    .or_else(|| update.get("id"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string)
                    .unwrap_or_else(|| self.state.next_activity_id("acp-tool"));
                let name = update
                    .get("title")
                    .or_else(|| update.get("kind"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty());
                let resolved_name = if kind == "tool_call" {
                    Some(name.unwrap_or("tool"))
                } else {
                    name
                };
                let status = normalize_acp_tool_status(
                    update.get("status").and_then(Value::as_str),
                    kind == "tool_call",
                );
                let input = extract_tool_input(update);
                let output = extract_tool_output(update);
                self.state.upsert_activity(
                    tool_id,
                    resolved_name,
                    (!input.is_empty()).then_some(input),
                    (!output.is_empty()).then_some(output),
                    status,
                    &mut out,
                );
            }
            "plan" => {
                if let Some(entries) = update.get("entries").and_then(Value::as_array) {
                    let active = entries.iter().find_map(|e| {
                        let st = e.get("status").and_then(Value::as_str).unwrap_or("");
                        if st == "in_progress" {
                            e.get("content").and_then(Value::as_str)
                        } else {
                            None
                        }
                    });
                    if let Some(step) = active {
                        self.state.emit_status(step.to_string(), &mut out);
                    }
                }
            }
            "current_mode_update" | "available_commands_update" | "user_message_chunk" | "" => {}
            other => {
                self.state.unknown_events.record(other);
            }
        }
        out
    }

    pub fn push_result(&mut self, result: &Value) -> Vec<CanonicalEvent> {
        let mut out = Vec::new();
        self.finalize_active_thinking(&mut out);
        if let Some(sid) = result.get("sessionId").and_then(Value::as_str) {
            self.state.capture_session_id(Some(sid), &mut out);
        }
        let usage_obj = result
            .get("usage")
            .or_else(|| result.get("_meta").and_then(|m| m.get("usage")));
        if let Some(u) = usage_obj {
            let prev = self.state.usage.clone();
            let input = u
                .get("inputTokens")
                .or_else(|| u.get("input_tokens"))
                .and_then(Value::as_u64)
                .unwrap_or(0);
            let output = u
                .get("outputTokens")
                .or_else(|| u.get("output_tokens"))
                .and_then(Value::as_u64)
                .unwrap_or(0);
            let cache_read = u
                .get("cachedReadTokens")
                .or_else(|| u.get("cache_read_input_tokens"))
                .and_then(Value::as_u64)
                .unwrap_or(0);
            let cache_write = u
                .get("cachedWriteTokens")
                .or_else(|| u.get("cache_creation_input_tokens"))
                .and_then(Value::as_u64)
                .unwrap_or(0);
            if input > 0 || output > 0 || cache_read > 0 || cache_write > 0 {
                self.state.usage.input_tokens = self.state.usage.input_tokens.max(input);
                self.state.usage.output_tokens = self.state.usage.output_tokens.max(output);
                self.state.usage.cached_input_tokens =
                    self.state.usage.cached_input_tokens.max(cache_read);
                self.state.usage.cache_write_tokens =
                    self.state.usage.cache_write_tokens.max(cache_write);
                self.state.usage.call_count = self.state.usage.call_count.max(1);
                self.state.emit_usage_if_changed(&prev, &mut out);
            }
        }
        out
    }

    pub fn push_error(&mut self, msg: &str) -> Vec<CanonicalEvent> {
        let mut out = Vec::new();
        if !msg.trim().is_empty() {
            self.state.error_message = Some(msg.trim().to_string());
            out.push(CanonicalEvent::Error {
                message: msg.trim().to_string(),
            });
        }
        out
    }

    pub fn activity_count(&self) -> usize {
        self.state.activities.len()
    }
}

impl StreamDecoder for AcpStreamDecoder {
    fn push_chunk(&mut self, chunk: &str) -> Vec<CanonicalEvent> {
        let mut out = Vec::new();
        for line in chunk.lines() {
            out.extend(self.push_line(line));
        }
        out
    }

    fn push_line(&mut self, line: &str) -> Vec<CanonicalEvent> {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            return Vec::new();
        }
        self.state.record_raw_line(trimmed);
        match parse_acp_incoming_line(trimmed) {
            Some(AcpIncomingMessage::SessionUpdate { session_id, update }) => {
                self.push_update(&session_id, &update)
            }
            Some(AcpIncomingMessage::Response { result, error, .. }) => {
                let mut out = Vec::new();
                if let Some(err) = error {
                    out.extend(self.push_error(&err.message));
                }
                if let Some(res) = result {
                    out.extend(self.push_result(&res));
                }
                out
            }
            Some(AcpIncomingMessage::ServerRequest { .. })
            | Some(AcpIncomingMessage::OtherNotification { .. })
            | None => Vec::new(),
        }
    }

    fn accumulated_len(&self) -> usize {
        self.state.accumulated.len()
    }

    fn finish(self: Box<Self>, stderr: &str) -> StreamFinishResult {
        self.state.finish(stderr)
    }
}

fn normalize_acp_tool_status(raw: Option<&str>, is_initial: bool) -> &'static str {
    match raw.unwrap_or("").to_ascii_lowercase().as_str() {
        "completed" | "done" | "success" => "completed",
        "failed" | "error" | "cancelled" | "canceled" => "error",
        "pending" | "in_progress" | "running" => "running",
        "" => {
            if is_initial {
                "running"
            } else {
                "completed"
            }
        }
        _ => "running",
    }
}

fn extract_content_text(update: &Value) -> Option<String> {
    if let Some(content) = update.get("content") {
        if let Some(text) = content.get("text").and_then(Value::as_str) {
            return Some(text.to_string());
        }
        if let Some(s) = content.as_str() {
            return Some(s.to_string());
        }
        if let Some(arr) = content.as_array() {
            let mut joined = String::new();
            for item in arr {
                if let Some(t) = item.get("text").and_then(Value::as_str) {
                    joined.push_str(t);
                } else if let Some(inner) = item.get("content").and_then(|c| c.get("text")).and_then(Value::as_str) {
                    joined.push_str(inner);
                }
            }
            if !joined.is_empty() {
                return Some(joined);
            }
        }
    }
    update.get("text").and_then(Value::as_str).map(ToString::to_string)
}

fn extract_tool_input(update: &Value) -> String {
    if let Some(raw) = update.get("rawInput") {
        if let Some(s) = raw.as_str() {
            return s.to_string();
        }
        if !raw.is_null() {
            return serde_json::to_string(raw).unwrap_or_default();
        }
    }
    if let Some(locs) = update.get("locations").and_then(Value::as_array) {
        let paths: Vec<&str> = locs
            .iter()
            .filter_map(|l| l.get("path").and_then(Value::as_str))
            .collect();
        if !paths.is_empty() {
            return paths.join(", ");
        }
    }
    String::new()
}

fn extract_tool_output(update: &Value) -> String {
    if let Some(raw) = update.get("rawOutput") {
        if let Some(s) = raw.as_str() {
            return s.to_string();
        }
        if !raw.is_null() {
            return serde_json::to_string(raw).unwrap_or_default();
        }
    }
    extract_content_text(update).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_acp_updates_and_builds_jsonrpc_messages() {
        let init = build_initialize_request(1, "AdeckDaemon", "0.1.0");
        assert_eq!(init["method"], "initialize");
        assert_eq!(init["params"]["protocolVersion"], ACP_PROTOCOL_VERSION);

        let mut decoder = Box::new(AcpStreamDecoder::new());
        let events_session = decoder.push_line(
            r#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"acp-sess-1"}}"#,
        );
        assert!(events_session.iter().any(|e| matches!(e, CanonicalEvent::SessionId { session_id } if session_id == "acp-sess-1")));

        let events_thought = decoder.push_line(
            r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"acp-sess-1","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Planning fix"}}}}"#,
        );
        assert!(events_thought.iter().any(|e| matches!(e, CanonicalEvent::Thinking { text, .. } if text == "Planning fix")));

        let events_tool_start = decoder.push_line(
            r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"acp-sess-1","update":{"sessionUpdate":"tool_call","toolCallId":"call-1","title":"Read Cargo.toml","kind":"read","status":"in_progress","rawInput":{"path":"Cargo.toml"}}}}"#,
        );
        assert!(events_tool_start.iter().any(|e| matches!(e, CanonicalEvent::Activity { activity } if activity.status == "running")));

        let events_tool_end = decoder.push_line(
            r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"acp-sess-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call-1","status":"completed","rawOutput":"[package]"}}}"#,
        );
        assert!(events_tool_end.iter().any(|e| matches!(e, CanonicalEvent::Activity { activity } if activity.status == "completed")));

        let events_delta = decoder.push_line(
            r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"acp-sess-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"All set."}}}}"#,
        );
        assert!(events_delta.iter().any(|e| matches!(e, CanonicalEvent::Delta { text } if text == "All set.")));

        let finished = decoder.finish("");
        assert_eq!(finished.cli_session_id.as_deref(), Some("acp-sess-1"));
        assert_eq!(finished.reply, "All set.");
        assert!(finished.unknown_event_types.is_empty());
    }
}
