use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};

use crate::cursor_store;
use crate::driver::{json_non_empty_str, parse_timestamp_secs};
use crate::ir::THINKING_ACTIVITY_NAME;
use crate::prompt_helpers::{
    claude_prompt_turn_id, has_prompt_text, is_claude_subagent_transcript_path,
};

const MAX_READ_BYTES: u64 = 64 * 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ToolUseRecord {
    pub id: String,
    pub name: String,
    pub input: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output: Option<String>,
    /// `"running" | "completed" | "failed"`
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp_secs: Option<f64>,
}

pub fn parse_tool_uses(agent_id: &str, path: &Path) -> Vec<ToolUseRecord> {
    if path.as_os_str().is_empty() {
        return Vec::new();
    }
    match agent_id.trim().to_ascii_lowercase().as_str() {
        "claude" => parse_claude_like(path, false),
        "cursor" | "cursor-cli" | "cursor-agent" | "agent" => parse_cursor(path),
        "codex" | "traecli" | "traex" | "trae" => parse_codex(path),
        "gemini" => parse_gemini(path),
        "agy" | "antigravity" | "google-antigravity" => parse_agy(path),
        "opencode" => parse_opencode(path),
        _ => Vec::new(),
    }
}

/// Stateful line-by-line accumulator for Claude & Cursor JSONL transcripts.
pub struct ClaudeLikeToolAccumulator {
    is_cursor: bool,
    include_sidechain: bool,
    active_prompt_id: Option<String>,
    cursor_turn_index: usize,
    indexes: HashMap<String, usize>,
    pub tools: Vec<ToolUseRecord>,
}

impl ClaudeLikeToolAccumulator {
    pub fn new(path: &Path, is_cursor: bool) -> Self {
        Self {
            is_cursor,
            include_sidechain: !is_cursor && is_claude_subagent_transcript_path(path),
            active_prompt_id: None,
            cursor_turn_index: 0,
            indexes: HashMap::new(),
            tools: Vec::new(),
        }
    }

    /// Consumes one parsed JSONL object and returns indices of newly inserted or updated tools.
    pub fn feed_json(&mut self, json: &serde_json::Value) -> Vec<usize> {
        let mut touched = Vec::new();
        let timestamp = parse_timestamp_secs(json.get("timestamp"));

        if !self.is_cursor
            && let Some(prompt_id) = claude_prompt_turn_id(json, self.include_sidechain)
        {
            self.active_prompt_id = Some(prompt_id);
        }

        let Some(message) = json.get("message") else {
            return touched;
        };

        if self.is_cursor {
            let role = json
                .get("role")
                .or_else(|| json.get("type"))
                .and_then(|v| v.as_str());
            if role == Some("user") && has_prompt_text(message.get("content")) {
                self.cursor_turn_index += 1;
                self.active_prompt_id = json_non_empty_str(json, &["promptId", "uuid"])
                    .map(ToString::to_string)
                    .or_else(|| Some(format!("cursor-turn-{}", self.cursor_turn_index)));
            }
        }

        let Some(blocks) = message.get("content").and_then(|v| v.as_array()) else {
            return touched;
        };
        let line_turn_id = json_non_empty_str(json, &["promptId"]).map(ToString::to_string);

        for (block_idx, block) in blocks.iter().enumerate() {
            let btype = block.get("type").and_then(|v| v.as_str()).unwrap_or("");
            match btype {
                "thinking" | "reasoning" => {
                    let Some(thinking) = json_non_empty_str(block, &["thinking", "text"]) else {
                        continue;
                    };
                    let base_id = json_non_empty_str(json, &["uuid"])
                        .or_else(|| json_non_empty_str(message, &["id"]))
                        .map(ToString::to_string)
                        .unwrap_or_else(|| format!("step-{}", self.tools.len()));
                    let id = format!("thinking-{base_id}-{block_idx}");
                    let idx = self.tools.len();
                    self.tools.push(ToolUseRecord {
                        id,
                        name: THINKING_ACTIVITY_NAME.to_string(),
                        input: thinking.to_string(),
                        output: None,
                        status: "completed".to_string(),
                        turn_id: line_turn_id
                            .clone()
                            .or_else(|| self.active_prompt_id.clone()),
                        timestamp_secs: timestamp,
                    });
                    touched.push(idx);
                }
                "tool_use" => {
                    let Some(name) = block.get("name").and_then(|v| v.as_str()) else {
                        continue;
                    };
                    let id = json_non_empty_str(block, &["id"])
                        .map(ToString::to_string)
                        .or_else(|| {
                            if self.is_cursor {
                                Some(format!("cursor-tool-{}", self.tools.len()))
                            } else {
                                None
                            }
                        });
                    let Some(id) = id else { continue };
                    let idx = self.tools.len();
                    self.indexes.insert(id.clone(), idx);
                    self.tools.push(ToolUseRecord {
                        id,
                        name: name.to_string(),
                        input: formatted_value(block.get("input")),
                        output: None,
                        status: if self.is_cursor {
                            "completed".to_string()
                        } else {
                            "running".to_string()
                        },
                        turn_id: line_turn_id
                            .clone()
                            .or_else(|| self.active_prompt_id.clone()),
                        timestamp_secs: timestamp,
                    });
                    touched.push(idx);
                }
                "tool_result" => {
                    let Some(id) = block.get("tool_use_id").and_then(|v| v.as_str()) else {
                        continue;
                    };
                    let Some(&idx) = self.indexes.get(id) else {
                        continue;
                    };
                    self.tools[idx].output = Some(formatted_value(block.get("content")));
                    let is_error = block
                        .get("is_error")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);
                    self.tools[idx].status = if is_error {
                        "failed".to_string()
                    } else {
                        "completed".to_string()
                    };
                    touched.push(idx);
                }
                _ => {}
            }
        }
        touched
    }

    pub fn index_of(&self, tool_id: &str) -> Option<usize> {
        self.indexes.get(tool_id).copied()
    }
}

pub fn parse_claude_like(path: &Path, is_cursor: bool) -> Vec<ToolUseRecord> {
    let Some(text) = read_bounded_text(path) else {
        return Vec::new();
    };
    let mut acc = ClaudeLikeToolAccumulator::new(path, is_cursor);
    for line in text.split('\n') {
        if line.is_empty() {
            continue;
        }
        if let Ok(json) = serde_json::from_str::<serde_json::Value>(line) {
            acc.feed_json(&json);
        }
    }
    acc.tools
}

pub fn parse_cursor(path: &Path) -> Vec<ToolUseRecord> {
    let path_str = path.to_string_lossy();
    let Some(store_messages) = cursor_store::load_messages_for_transcript(&path_str) else {
        return parse_claude_like(path, true);
    };
    if store_messages.is_empty() {
        return parse_claude_like(path, true);
    }

    let mut tools: Vec<ToolUseRecord> = Vec::new();
    let mut indexes: HashMap<String, usize> = HashMap::new();
    let mut active_turn_id: Option<String> = None;
    let mut turn_index = 0usize;

    for entry in store_messages {
        match entry.role.as_str() {
            "user" => {
                if cursor_store::is_real_cursor_user_prompt(&entry.content) {
                    turn_index += 1;
                    active_turn_id = Some(format!("cursor-turn-{turn_index}"));
                }
            }
            "assistant" => {
                let Some(blocks) = entry.content.as_array() else {
                    continue;
                };
                for (block_idx, block) in blocks.iter().enumerate() {
                    let btype = block.get("type").and_then(|v| v.as_str()).unwrap_or("");
                    match btype {
                        "reasoning" | "thinking" => {
                            let Some(thinking) =
                                json_non_empty_str(block, &["text", "thinking"])
                            else {
                                continue;
                            };
                            tools.push(ToolUseRecord {
                                id: format!("cursor-thinking-{turn_index}-{}-{block_idx}", tools.len()),
                                name: THINKING_ACTIVITY_NAME.to_string(),
                                input: thinking.to_string(),
                                output: None,
                                status: "completed".to_string(),
                                turn_id: active_turn_id.clone(),
                                timestamp_secs: None,
                            });
                        }
                        "tool-call" | "tool_use" => {
                            let Some(name) = json_non_empty_str(block, &["toolName", "name"])
                            else {
                                continue;
                            };
                            let id = json_non_empty_str(block, &["toolCallId", "id"])
                                .map(ToString::to_string)
                                .unwrap_or_else(|| format!("cursor-tool-{}", tools.len()));
                            indexes.insert(id.clone(), tools.len());
                            tools.push(ToolUseRecord {
                                id,
                                name: name.to_string(),
                                input: formatted_value(
                                    block.get("args").or_else(|| block.get("input")),
                                ),
                                output: None,
                                status: "completed".to_string(),
                                turn_id: active_turn_id.clone(),
                                timestamp_secs: None,
                            });
                        }
                        _ => {}
                    }
                }
            }
            "tool" => {
                let Some(blocks) = entry.content.as_array() else {
                    continue;
                };
                for block in blocks {
                    let btype = block.get("type").and_then(|v| v.as_str()).unwrap_or("");
                    if btype != "tool-result" && btype != "tool_result" {
                        continue;
                    }
                    let Some(id) = json_non_empty_str(block, &["toolCallId", "tool_use_id"])
                    else {
                        continue;
                    };
                    let Some(&idx) = indexes.get(id) else {
                        continue;
                    };
                    let result_val = block
                        .get("result")
                        .or_else(|| block.get("experimental_content"))
                        .or_else(|| block.get("content"));
                    let output = formatted_value(result_val);
                    if !output.is_empty() {
                        tools[idx].output = Some(output);
                    }
                    let is_error = block
                        .get("isError")
                        .or_else(|| block.get("is_error"))
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);
                    if is_error {
                        tools[idx].status = "failed".to_string();
                    }
                }
            }
            _ => {}
        }
    }
    tools
}

/// Stateful line-by-line accumulator for Codex & TraeCli rollout JSONL transcripts.
#[derive(Default)]
pub struct CodexToolAccumulator {
    line_idx: usize,
    active_turn_id: Option<String>,
    last_thinking_by_turn: HashMap<String, String>,
    indexes: HashMap<String, usize>,
    pub tools: Vec<ToolUseRecord>,
}

impl CodexToolAccumulator {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn feed_json(&mut self, json: &serde_json::Value) -> Vec<usize> {
        let line_idx = self.line_idx;
        self.line_idx += 1;
        let mut touched = Vec::new();

        let top_type = json.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let timestamp = parse_timestamp_secs(json.get("timestamp"));

        if top_type == "turn_context" {
            if let Some(tid) = json
                .get("payload")
                .and_then(|p| json_non_empty_str(p, &["turn_id"]))
            {
                self.active_turn_id = Some(tid.to_string());
            }
            return touched;
        }

        if top_type == "event_msg" {
            if let Some(payload) = json.get("payload") {
                let ptype = payload.get("type").and_then(|v| v.as_str()).unwrap_or("");
                if ptype == "agent_reasoning"
                    && let Some(reasoning) = json_non_empty_str(payload, &["text"])
                {
                    let turn_key = self.active_turn_id.clone().unwrap_or_default();
                    if self.last_thinking_by_turn.get(&turn_key).map(String::as_str)
                        != Some(reasoning)
                    {
                        self.last_thinking_by_turn
                            .insert(turn_key, reasoning.to_string());
                        let idx = self.tools.len();
                        self.tools.push(ToolUseRecord {
                            id: format!("codex-thinking-event-{line_idx}"),
                            name: THINKING_ACTIVITY_NAME.to_string(),
                            input: reasoning.to_string(),
                            output: None,
                            status: "completed".to_string(),
                            turn_id: self.active_turn_id.clone(),
                            timestamp_secs: timestamp,
                        });
                        touched.push(idx);
                    }
                } else if ptype == "plan_update"
                    && let Some(plan) = payload.get("plan").and_then(|v| v.as_array())
                    && !plan.is_empty()
                {
                    let mut obj = serde_json::Map::new();
                    obj.insert("plan".to_string(), serde_json::Value::Array(plan.clone()));
                    if let Some(exp) = json_non_empty_str(payload, &["explanation"]) {
                        obj.insert(
                            "explanation".to_string(),
                            serde_json::Value::String(exp.to_string()),
                        );
                    }
                    let formatted = formatted_value(Some(&serde_json::Value::Object(obj)));
                    let duplicate_of_prev = self.tools.last().is_some_and(|prev| {
                        crate::checklist::is_checklist_tool_name(&prev.name)
                            && prev.input == formatted
                    });
                    if !duplicate_of_prev {
                        let idx = self.tools.len();
                        self.tools.push(ToolUseRecord {
                            id: format!("codex-plan-event-{line_idx}"),
                            name: "update_plan".to_string(),
                            input: formatted,
                            output: None,
                            status: "completed".to_string(),
                            turn_id: self.active_turn_id.clone(),
                            timestamp_secs: timestamp,
                        });
                        touched.push(idx);
                    }
                }
            }
            return touched;
        }

        let items: Vec<&serde_json::Value> = if top_type == "response_item" {
            json.get("payload").into_iter().collect()
        } else if top_type == "history_mutation"
            && json
                .get("payload")
                .and_then(|p| p.get("operation"))
                .and_then(|v| v.as_str())
                == Some("append")
        {
            if let Some(tid) = json
                .get("payload")
                .and_then(|p| json_non_empty_str(p, &["turn_id"]))
            {
                self.active_turn_id = Some(tid.to_string());
            }
            json.get("payload")
                .and_then(|p| p.get("items"))
                .and_then(|v| v.as_array())
                .map(|a| a.iter().collect())
                .unwrap_or_default()
        } else {
            return touched;
        };

        for (item_offset, payload) in items.into_iter().enumerate() {
            let ptype = payload.get("type").and_then(|v| v.as_str()).unwrap_or("");
            match ptype {
                "reasoning" => {
                    let Some(reasoning) = codex_reasoning_text(payload) else {
                        continue;
                    };
                    let turn_key = self.active_turn_id.clone().unwrap_or_default();
                    if self.last_thinking_by_turn.get(&turn_key).map(String::as_str)
                        == Some(reasoning.as_str())
                    {
                        continue;
                    }
                    self.last_thinking_by_turn
                        .insert(turn_key, reasoning.clone());
                    let id = json_non_empty_str(payload, &["id"])
                        .map(|s| format!("codex-thinking-{s}"))
                        .unwrap_or_else(|| format!("codex-thinking-{line_idx}-{item_offset}"));
                    let idx = self.tools.len();
                    self.tools.push(ToolUseRecord {
                        id,
                        name: THINKING_ACTIVITY_NAME.to_string(),
                        input: reasoning,
                        output: None,
                        status: "completed".to_string(),
                        turn_id: self.active_turn_id.clone(),
                        timestamp_secs: timestamp,
                    });
                    touched.push(idx);
                }
                "function_call" | "custom_tool_call" | "mcp_tool_call" => {
                    let id = json_non_empty_str(payload, &["call_id", "id"])
                        .map(ToString::to_string)
                        .unwrap_or_else(|| format!("codex-tool-{line_idx}-{item_offset}"));
                    let name = json_non_empty_str(payload, &["name", "tool_name", "server"])
                        .unwrap_or("Tool")
                        .to_string();
                    let raw_input = payload
                        .get("arguments")
                        .or_else(|| payload.get("input"))
                        .or_else(|| payload.get("params"));
                    let idx = self.tools.len();
                    self.indexes.insert(id.clone(), idx);
                    self.tools.push(ToolUseRecord {
                        id,
                        name,
                        input: formatted_value(raw_input),
                        output: None,
                        status: "running".to_string(),
                        turn_id: self.active_turn_id.clone(),
                        timestamp_secs: timestamp,
                    });
                    touched.push(idx);
                }
                "function_call_output" | "custom_tool_call_output" | "mcp_tool_call_output" => {
                    let Some(id) = json_non_empty_str(payload, &["call_id", "id"]) else {
                        continue;
                    };
                    let Some(&idx) = self.indexes.get(id) else {
                        continue;
                    };
                    let out_val = payload
                        .get("output")
                        .or_else(|| payload.get("result"))
                        .or_else(|| payload.get("content"));
                    self.tools[idx].output = Some(formatted_value(out_val));
                    self.tools[idx].status = if output_indicates_failure(out_val) {
                        "failed".to_string()
                    } else {
                        "completed".to_string()
                    };
                    touched.push(idx);
                }
                _ => {}
            }
        }
        touched
    }

    pub fn skip_raw_line(&mut self) {
        self.line_idx += 1;
    }

    pub fn index_of(&self, tool_id: &str) -> Option<usize> {
        self.indexes.get(tool_id).copied()
    }
}

pub fn parse_codex(path: &Path) -> Vec<ToolUseRecord> {
    let Some(text) = read_bounded_text(path) else {
        return Vec::new();
    };
    let mut acc = CodexToolAccumulator::new();
    for line in text.split('\n') {
        if line.is_empty() {
            acc.skip_raw_line();
            continue;
        }
        if let Ok(json) = serde_json::from_str::<serde_json::Value>(line) {
            acc.feed_json(&json);
        } else {
            acc.skip_raw_line();
        }
    }
    acc.tools
}

fn codex_reasoning_text(payload: &serde_json::Value) -> Option<String> {
    if let Some(summary) = payload.get("summary").and_then(|v| v.as_array()) {
        let parts: Vec<&str> = summary
            .iter()
            .filter_map(|item| json_non_empty_str(item, &["text"]))
            .collect();
        if !parts.is_empty() {
            return Some(parts.join("\n\n"));
        }
    }
    if let Some(content) = payload.get("content").and_then(|v| v.as_array()) {
        let parts: Vec<&str> = content
            .iter()
            .filter_map(|item| json_non_empty_str(item, &["text"]))
            .collect();
        if !parts.is_empty() {
            return Some(parts.join("\n\n"));
        }
    }
    json_non_empty_str(payload, &["text"]).map(ToString::to_string)
}

pub fn parse_gemini(path: &Path) -> Vec<ToolUseRecord> {
    let Ok(data) = fs::read(path) else {
        return Vec::new();
    };
    let Ok(json) = serde_json::from_slice::<serde_json::Value>(&data) else {
        return Vec::new();
    };
    let Some(messages) = json.get("messages").and_then(|v| v.as_array()) else {
        return Vec::new();
    };
    let mut tools: Vec<ToolUseRecord> = Vec::new();
    let mut indexes: HashMap<String, usize> = HashMap::new();

    for message in messages {
        let timestamp = parse_timestamp_secs(message.get("timestamp"));
        let Some(blocks) = message.get("content").and_then(|v| v.as_array()) else {
            continue;
        };
        for block in blocks {
            if let Some(call) = block.get("functionCall")
                && let Some(name) = json_non_empty_str(call, &["name"])
            {
                let id = json_non_empty_str(call, &["id"])
                    .map(ToString::to_string)
                    .unwrap_or_else(|| format!("gemini-call-{}", tools.len()));
                indexes.insert(id.clone(), tools.len());
                tools.push(ToolUseRecord {
                    id,
                    name: name.to_string(),
                    input: formatted_value(call.get("args")),
                    output: None,
                    status: "running".to_string(),
                    turn_id: None,
                    timestamp_secs: timestamp,
                });
            } else if let Some(resp) = block.get("functionResponse") {
                let idx = json_non_empty_str(resp, &["id"])
                    .and_then(|id| indexes.get(id).copied())
                    .or_else(|| tools.len().checked_sub(1));
                if let Some(idx) = idx {
                    tools[idx].output = Some(formatted_value(resp.get("response")));
                    tools[idx].status = "completed".to_string();
                }
            }
        }
    }
    tools
}

/// Stateful line-by-line accumulator for Antigravity JSONL transcripts.
#[derive(Default)]
pub struct AgyToolAccumulator {
    full_cursor: crate::transcript_paths::AgyFullStepCursor,
    pending_queue: Vec<usize>,
    active_turn_id: Option<String>,
    turn_index: usize,
    pub tools: Vec<ToolUseRecord>,
}

impl AgyToolAccumulator {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_path(path: &Path) -> Self {
        Self {
            full_cursor: crate::transcript_paths::AgyFullStepCursor::new(path),
            ..Self::default()
        }
    }

    pub fn feed_json(&mut self, json: &serde_json::Value) -> Vec<usize> {
        let mut touched = Vec::new();
        let Some(typ) = json.get("type").and_then(|v| v.as_str()) else {
            return touched;
        };
        let timestamp = parse_timestamp_secs(json.get("created_at"))
            .or_else(|| parse_timestamp_secs(json.get("timestamp")));

        match typ {
            "USER_INPUT" => {
                self.turn_index += 1;
                self.active_turn_id = json
                    .get("step_index")
                    .and_then(|v| v.as_i64())
                    .map(|idx| format!("agy-step-{idx}"))
                    .or_else(|| Some(format!("agy-turn-{}", self.turn_index)));
                self.pending_queue.clear();
            }
            "PLANNER_RESPONSE" => {
                let explicit_step_index = json.get("step_index").and_then(|v| v.as_i64());
                let step_index = explicit_step_index.unwrap_or(self.tools.len() as i64);
                let compact_thinking = json_non_empty_str(json, &["thinking"]);
                let thinking_truncated =
                    crate::transcript_paths::json_has_truncated_field(json, &["thinking"])
                        || compact_thinking
                            .is_some_and(crate::transcript_paths::text_contains_truncation_marker);
                let tools_truncated =
                    crate::transcript_paths::json_has_truncated_field(json, &["tool_calls"]);
                let mut full_step: Option<serde_json::Value> = None;
                let mut full_step_loaded = false;
                if thinking_truncated || tools_truncated {
                    full_step = explicit_step_index.and_then(|idx| self.full_cursor.load_step(idx));
                    full_step_loaded = true;
                }

                if let Some(thinking) = compact_thinking {
                    let effective_thinking = if thinking_truncated {
                        full_step
                            .as_ref()
                            .and_then(|full| json_non_empty_str(full, &["thinking"]))
                            .unwrap_or(thinking)
                    } else {
                        thinking
                    };
                    let idx = self.tools.len();
                    self.tools.push(ToolUseRecord {
                        id: format!("agy-thinking-{step_index}"),
                        name: THINKING_ACTIVITY_NAME.to_string(),
                        input: effective_thinking.to_string(),
                        output: None,
                        status: "completed".to_string(),
                        turn_id: self.active_turn_id.clone(),
                        timestamp_secs: timestamp,
                    });
                    touched.push(idx);
                }
                if let Some(calls) = json.get("tool_calls").and_then(|v| v.as_array()) {
                    for (offset, call) in calls.iter().enumerate() {
                        let name = json_non_empty_str(call, &["name"]).unwrap_or("Tool");
                        let mut decoded_args = decode_agy_tool_args(call.get("args"));
                        let needs_recovery = tools_truncated
                            || (crate::checklist::is_checklist_tool_name(name)
                                && !crate::checklist::args_have_parseable_checklist_items(
                                    decoded_args.as_ref(),
                                ));
                        if needs_recovery {
                            if !full_step_loaded {
                                full_step = explicit_step_index
                                    .and_then(|idx| self.full_cursor.load_step(idx));
                                full_step_loaded = true;
                            }
                            if let Some(full_call) = full_step
                                .as_ref()
                                .and_then(|full| full.get("tool_calls").and_then(|v| v.as_array()))
                                .and_then(|arr| arr.get(offset))
                            {
                                decoded_args = decode_agy_tool_args(full_call.get("args"));
                            }
                        }
                        let idx = self.tools.len();
                        self.tools.push(ToolUseRecord {
                            id: format!("agy-tool-{step_index}-{offset}"),
                            name: name.to_string(),
                            input: formatted_value(decoded_args.as_ref()),
                            output: None,
                            status: "running".to_string(),
                            turn_id: self.active_turn_id.clone(),
                            timestamp_secs: timestamp,
                        });
                        self.pending_queue.push(idx);
                        touched.push(idx);
                    }
                }
            }
            "GENERIC" => {
                if self.pending_queue.is_empty() {
                    return touched;
                }
                let idx = self.pending_queue.remove(0);
                let mut output = formatted_value(json.get("content"));
                let content_truncated =
                    crate::transcript_paths::json_has_truncated_field(json, &["content"])
                        || crate::transcript_paths::text_contains_truncation_marker(&output);
                if content_truncated
                    && let Some(step_index) = json.get("step_index").and_then(|v| v.as_i64())
                    && let Some(full_step) = self.full_cursor.load_step(step_index)
                {
                    let recovered_output = formatted_value(full_step.get("content"));
                    if !recovered_output.is_empty() {
                        output = recovered_output;
                    }
                }
                if !output.is_empty() {
                    self.tools[idx].output = Some(output);
                }
                let status_str = json
                    .get("status")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_ascii_uppercase();
                self.tools[idx].status = if matches!(
                    status_str.as_str(),
                    "ERROR" | "FAILED" | "CANCELED" | "CANCELLED"
                ) {
                    "failed".to_string()
                } else {
                    "completed".to_string()
                };
                touched.push(idx);
            }
            _ => {}
        }
        touched
    }
}

pub fn parse_agy(path: &Path) -> Vec<ToolUseRecord> {
    let Some(text) = read_bounded_text(path) else {
        return Vec::new();
    };
    let mut acc = AgyToolAccumulator::with_path(path);
    for line in text.split('\n') {
        if line.is_empty() {
            continue;
        }
        if let Ok(json) = serde_json::from_str::<serde_json::Value>(line) {
            acc.feed_json(&json);
        }
    }
    acc.tools
}

pub fn decode_agy_tool_args(raw: Option<&serde_json::Value>) -> Option<serde_json::Value> {
    let raw = raw?;
    let Some(obj) = raw.as_object() else {
        return Some(raw.clone());
    };
    let mut decoded = serde_json::Map::with_capacity(obj.len());
    for (k, v) in obj {
        if let Some(s) = v.as_str()
            && let Ok(parsed) = serde_json::from_str::<serde_json::Value>(s)
        {
            decoded.insert(k.clone(), parsed);
        } else {
            decoded.insert(k.clone(), v.clone());
        }
    }
    Some(serde_json::Value::Object(decoded))
}

pub fn parse_opencode(path: &Path) -> Vec<ToolUseRecord> {
    let raw = path.to_string_lossy();
    let Some((db_path, session_id)) = raw.split_once('#') else {
        return Vec::new();
    };
    let Ok(conn) = Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) else {
        return Vec::new();
    };
    let Ok(mut stmt) = conn.prepare(
        "SELECT p.id, p.message_id, p.data, p.time_created \
         FROM part p \
         WHERE p.session_id = ?1 \
         ORDER BY p.time_created ASC \
         LIMIT 800",
    ) else {
        return Vec::new();
    };
    let Ok(mut rows) = stmt.query([session_id]) else {
        return Vec::new();
    };
    let mut tools = Vec::new();
    while let Ok(Some(row)) = rows.next() {
        let Ok(id) = row.get::<_, String>(0) else {
            continue;
        };
        let message_id: String = row.get(1).unwrap_or_default();
        let Ok(raw_json) = row.get::<_, String>(2) else {
            continue;
        };
        let time_ms: i64 = row.get(3).unwrap_or(0);
        let Ok(json) = serde_json::from_str::<serde_json::Value>(&raw_json) else {
            continue;
        };
        let typ = json.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if typ != "tool" && typ != "tool_use" {
            continue;
        }
        let state = json.get("state");
        let name = json_non_empty_str(&json, &["tool", "name"]).unwrap_or("Tool");
        let input = formatted_value(state.and_then(|s| s.get("input")).or_else(|| json.get("input")));
        let output_raw = state
            .and_then(|s| s.get("output"))
            .or_else(|| json.get("output"));
        let output = output_raw
            .map(|v| formatted_value(Some(v)))
            .filter(|s| !s.is_empty());
        let raw_status = state
            .and_then(|s| s.get("status"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let status = match raw_status.as_str() {
            "error" | "failed" => "failed",
            "running" | "pending" => "running",
            _ => "completed",
        };
        tools.push(ToolUseRecord {
            id,
            name: name.to_string(),
            input,
            output,
            status: status.to_string(),
            turn_id: (!message_id.is_empty()).then_some(message_id),
            timestamp_secs: if time_ms > 0 {
                Some(time_ms as f64 / 1000.0)
            } else {
                None
            },
        });
    }
    tools
}

pub fn read_bounded_text(path: &Path) -> Option<String> {
    let mut file = File::open(path).ok()?;
    let size = file.metadata().ok()?.len();
    let mut data = Vec::new();
    if size > MAX_READ_BYTES {
        file.seek(SeekFrom::Start(size - MAX_READ_BYTES)).ok()?;
        file.read_to_end(&mut data).ok()?;
        if let Some(nl) = data.iter().position(|&b| b == b'\n') {
            data.drain(..=nl);
        }
    } else {
        file.read_to_end(&mut data).ok()?;
    }
    Some(String::from_utf8_lossy(&data).into_owned())
}

pub fn formatted_value(val: Option<&serde_json::Value>) -> String {
    let Some(val) = val else {
        return String::new();
    };
    match val {
        serde_json::Value::Null => String::new(),
        serde_json::Value::String(s) => {
            let trimmed = s.trim();
            if (trimmed.starts_with('{') || trimmed.starts_with('['))
                && let Ok(parsed) = serde_json::from_str::<serde_json::Value>(trimmed)
                && let Ok(pretty) = serde_json::to_string_pretty(&parsed)
            {
                return pretty;
            }
            s.clone()
        }
        serde_json::Value::Object(_) | serde_json::Value::Array(_) => {
            serde_json::to_string_pretty(val).unwrap_or_default()
        }
        other => other.to_string(),
    }
}

pub fn output_indicates_failure(val: Option<&serde_json::Value>) -> bool {
    let Some(val) = val else {
        return false;
    };
    if let Some(obj) = val.as_object() {
        if obj.get("is_error").and_then(|v| v.as_bool()) == Some(true) {
            return true;
        }
        if let Some(code) = obj
            .get("exit_code")
            .or_else(|| obj.get("exitCode"))
            .and_then(|v| v.as_i64())
            && code != 0
        {
            return true;
        }
    }
    false
}
