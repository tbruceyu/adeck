use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use chrono::{FixedOffset, NaiveDateTime, TimeZone};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::driver::parse_timestamp_secs;
use crate::drivers::AgentRegistry;
use crate::session_store::AgentSessionStore;

/// Metadata extracted from a Codex or TraeCli rollout first-line `session_meta` record.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CodexRolloutSubagentMeta {
    pub thread_id: String,
    pub parent_thread_id: String,
    pub depth: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_role: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_nickname: Option<String>,
}

/// Metadata parsed from Claude Code `<session>/subagents/agent-<id>.meta.json`.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct ClaudeSubagentMeta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_type: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spawn_depth: Option<i64>,
    #[serde(default)]
    pub finished: bool,
    #[serde(default)]
    pub stopped_by_user: bool,
}

/// Aggregated statistics extracted from a Claude Code subagent JSONL transcript.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct ClaudeSubagentStats {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_timestamp_secs: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_timestamp_secs: Option<f64>,
    #[serde(default)]
    pub input_tokens: u64,
    #[serde(default)]
    pub output_tokens: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_prompt: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_prompt_prefix: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_tool_activity: Option<String>,
    #[serde(default)]
    pub saw_end_turn: bool,
}

/// Aggregated statistics extracted from a Codex / TraeCli subagent rollout JSONL.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct CodexRolloutStats {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_timestamp_secs: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_timestamp_secs: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_at_secs: Option<f64>,
    #[serde(default)]
    pub input_tokens: u64,
    #[serde(default)]
    pub output_tokens: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_prompt: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_prompt_prefix: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_tool_activity: Option<String>,
    #[serde(default)]
    pub latest_turn_started: bool,
    /// `"completed"`, `"stopped"`, or `"failed"` when a terminal event was observed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal_status: Option<String>,
}

/// Task / Agent call recorded in a Cursor parent transcript that spawned a subagent.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CursorParentTaskCall {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subagent_type: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    pub prompt_prefix: String,
}

/// Aggregated statistics extracted from a Cursor subagent JSONL transcript.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct CursorSubagentStats {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parsed_start_secs: Option<f64>,
    #[serde(default)]
    pub query_prefix: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_prompt_line: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_tool_activity: Option<String>,
    /// `"completed"`, `"stopped"`, or `"failed"` when `turn_ended` was observed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_ended_status: Option<String>,
}

/// Invocation metadata parsed from Antigravity (`agy`) parent `invoke_subagent` calls.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct AgyInvokeSubagentMeta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub type_name: Option<String>,
    pub prompt: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub started_at_secs: Option<f64>,
}

// MARK: - Codex / TraeCli Rollout Subagent Metadata

/// Fast first-line prefix inspection (reads at most 8 KiB) so scanning
/// hundreds of Codex/TraeCli rollouts never touches multi-MB base instructions.
pub fn parse_codex_rollout_subagent_meta_path(path: &Path) -> Option<CodexRolloutSubagentMeta> {
    let mut file = File::open(path).ok()?;
    let mut buf = vec![0u8; 8192];
    let n = file.read(&mut buf).ok()?;
    if n == 0 {
        return None;
    }
    let prefix = String::from_utf8_lossy(&buf[..n]);
    let filename = path.file_name().and_then(|s| s.to_str()).unwrap_or("");
    let fallback_id = extract_codex_session_id(filename);
    parse_codex_rollout_subagent_meta_prefix(&prefix, &fallback_id)
}

pub fn parse_codex_rollout_subagent_meta_prefix(
    prefix: &str,
    fallback_thread_id: &str,
) -> Option<CodexRolloutSubagentMeta> {
    if !prefix.contains("\"subagent\"") || !prefix.contains("\"parent_thread_id\"") {
        return None;
    }
    // Try full JSON decode first when the prefix already contains the complete line.
    if let Some(nl) = prefix.find('\n')
        && let Ok(val) = serde_json::from_str::<Value>(&prefix[..nl])
        && let Some(payload) = val.get("payload").and_then(|v| v.as_object())
        && let Some(source) = payload.get("source").and_then(|v| v.as_object())
        && let Some(subagent) = source.get("subagent").and_then(|v| v.as_object())
    {
        let spawn = subagent
            .get("thread_spawn")
            .and_then(|v| v.as_object())
            .unwrap_or(subagent);
        if let Some(parent_id) = spawn
            .get("parent_thread_id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
        {
            let thread_id = payload
                .get("id")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(fallback_thread_id)
                .to_string();
            let depth = spawn
                .get("depth")
                .and_then(|v| v.as_i64())
                .unwrap_or(1)
                .max(1);
            let role = non_empty(spawn.get("agent_role").and_then(|v| v.as_str()))
                .or_else(|| non_empty(payload.get("agent_role").and_then(|v| v.as_str())));
            let nick = non_empty(spawn.get("agent_nickname").and_then(|v| v.as_str()))
                .or_else(|| non_empty(payload.get("agent_nickname").and_then(|v| v.as_str())));
            return Some(CodexRolloutSubagentMeta {
                thread_id,
                parent_thread_id: parent_id.to_string(),
                depth,
                agent_role: role,
                agent_nickname: nick,
            });
        }
    }

    // Prefix-only extraction for huge session_meta lines (e.g. TraeCli base instructions).
    let parent_id = extract_json_string_after_key("parent_thread_id", prefix)?;
    if parent_id.is_empty() {
        return None;
    }
    let thread_id = extract_json_string_after_key("id", prefix)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| fallback_thread_id.to_string());
    let depth = extract_json_int_after_key("depth", prefix)
        .unwrap_or(1)
        .max(1);
    let role = non_empty(extract_json_string_after_key("agent_role", prefix).as_deref());
    let nick = non_empty(extract_json_string_after_key("agent_nickname", prefix).as_deref());

    Some(CodexRolloutSubagentMeta {
        thread_id,
        parent_thread_id: parent_id,
        depth,
        agent_role: role,
        agent_nickname: nick,
    })
}

pub fn extract_codex_session_id(filename: &str) -> String {
    let name = filename.strip_suffix(".jsonl").unwrap_or(filename);
    let parts: Vec<&str> = name.split('-').collect();
    // rollout-YYYY-MM-DDThh-mm-ss-{8}-{4}-{4}-{4}-{12}
    if parts.len() >= 11 {
        return parts[parts.len() - 5..].join("-");
    }
    name.to_string()
}

fn extract_json_string_after_key(key: &str, text: &str) -> Option<String> {
    let needle = format!("\"{key}\"");
    let pos = text.find(&needle)?;
    let rest = &text[pos + needle.len()..];
    let bytes = rest.as_bytes();
    let mut i = 0;
    while i < bytes.len() && matches!(bytes[i], b' ' | b'\t' | b':') {
        i += 1;
    }
    if i >= bytes.len() || bytes[i] != b'"' {
        return None;
    }
    let mut chars = rest[i + 1..].chars();
    let mut out = String::new();
    let mut escaped = false;
    while let Some(ch) = chars.next() {
        if escaped {
            out.push(ch);
            escaped = false;
        } else if ch == '\\' {
            escaped = true;
        } else if ch == '"' {
            return Some(out);
        } else {
            out.push(ch);
        }
    }
    None
}

fn extract_json_int_after_key(key: &str, text: &str) -> Option<i64> {
    let needle = format!("\"{key}\"");
    let pos = text.find(&needle)?;
    let rest = &text[pos + needle.len()..];
    let trimmed = rest.trim_start_matches(|c| c == ' ' || c == '\t' || c == ':');
    let digits: String = trimmed.chars().take_while(|c| c.is_ascii_digit()).collect();
    digits.parse::<i64>().ok()
}

// MARK: - Claude Code Subagents

pub fn parse_claude_subagent_meta(path: &Path) -> Option<ClaudeSubagentMeta> {
    let data = std::fs::read(path).ok()?;
    let val: Value = serde_json::from_slice(&data).ok()?;
    let obj = val.as_object()?;
    Some(ClaudeSubagentMeta {
        agent_type: obj
            .get("agentType")
            .and_then(|v| v.as_str())
            .map(str::to_string),
        name: obj.get("name").and_then(|v| v.as_str()).map(str::to_string),
        description: obj
            .get("description")
            .and_then(|v| v.as_str())
            .map(str::to_string),
        parent_agent_id: obj
            .get("parentAgentId")
            .and_then(|v| v.as_str())
            .map(str::to_string),
        spawn_depth: obj.get("spawnDepth").and_then(|v| v.as_i64()),
        finished: obj
            .get("finished")
            .and_then(|v| v.as_bool())
            .unwrap_or(false),
        stopped_by_user: obj
            .get("stoppedByUser")
            .and_then(|v| v.as_bool())
            .unwrap_or(false),
    })
}

pub fn parse_claude_subagent_jsonl_stats(path: &Path) -> ClaudeSubagentStats {
    let mut stats = ClaudeSubagentStats::default();
    let Some(text) = read_text_bounded(path, 8 * 1024 * 1024) else {
        return stats;
    };

    let mut usage_by_key: HashMap<String, (u64, u64)> = HashMap::new();
    let mut usage_order: Vec<String> = Vec::new();
    let mut anon_counter: usize = 0;

    for line in text.split('\n') {
        if line.is_empty() {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let Some(obj) = val.as_object() else {
            continue;
        };
        if let Some(ts) = parse_timestamp_secs(obj.get("timestamp")) {
            if stats.first_timestamp_secs.is_none() {
                stats.first_timestamp_secs = Some(ts);
            }
            stats.last_timestamp_secs = Some(ts);
        }

        let entry_type = obj.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let Some(message) = obj.get("message").and_then(|v| v.as_object()) else {
            continue;
        };

        if entry_type == "user" && stats.first_prompt.is_none() {
            if let Some(full) = message.get("content").and_then(extract_full_text) {
                let trimmed = full.trim();
                if !trimmed.is_empty() {
                    stats.first_prompt_prefix = Some(prefix_chars(trimmed, 200));
                    stats.first_prompt = clean_first_line(trimmed);
                }
            }
        }

        if entry_type == "assistant" {
            if message.get("stop_reason").and_then(|v| v.as_str()) == Some("end_turn") {
                stats.saw_end_turn = true;
            }
            if let Some(usage) = message.get("usage").and_then(|v| v.as_object()) {
                let input = value_u64(usage.get("input_tokens"))
                    .saturating_add(value_u64(usage.get("cache_read_input_tokens")))
                    .saturating_add(value_u64(usage.get("cache_creation_input_tokens")));
                let output = value_u64(usage.get("output_tokens"));
                let key = if let Some(msg_id) = message
                    .get("id")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                {
                    msg_id.to_string()
                } else if let Some(req_id) = obj
                    .get("requestId")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                {
                    req_id.to_string()
                } else {
                    anon_counter += 1;
                    format!("anon-{anon_counter}")
                };
                if !usage_by_key.contains_key(&key) {
                    usage_order.push(key.clone());
                }
                usage_by_key.insert(key, (input, output));
            }

            if let Some(blocks) = message.get("content").and_then(|v| v.as_array()) {
                for block in blocks {
                    if block.get("type").and_then(|v| v.as_str()) == Some("tool_use") {
                        let tool_name = block
                            .get("name")
                            .and_then(|v| v.as_str())
                            .unwrap_or("Tool");
                        let tool_input = block.get("input").and_then(|v| v.as_object());
                        stats.latest_tool_activity = Some(summarize_tool_call(tool_name, tool_input));
                        stats.saw_end_turn = false;
                    }
                }
            }
        }
    }

    for key in usage_order {
        if let Some((input, output)) = usage_by_key.get(&key) {
            stats.input_tokens = stats.input_tokens.saturating_add(*input);
            stats.output_tokens = stats.output_tokens.saturating_add(*output);
        }
    }
    stats
}

// MARK: - Codex & TraeCli Rollout Stats

pub fn parse_codex_rollout_stats(path: &Path) -> CodexRolloutStats {
    let mut stats = CodexRolloutStats::default();
    let Some(text) = read_text_bounded(path, 8 * 1024 * 1024) else {
        return stats;
    };

    for line in text.split('\n') {
        if line.is_empty() {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let Some(obj) = val.as_object() else {
            continue;
        };
        let ts = parse_timestamp_secs(obj.get("timestamp"));
        if let Some(t) = ts {
            if stats.first_timestamp_secs.is_none() {
                stats.first_timestamp_secs = Some(t);
            }
            stats.last_timestamp_secs = Some(t);
        }

        let entry_type = obj.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let Some(payload) = obj.get("payload").and_then(|v| v.as_object()) else {
            continue;
        };

        if entry_type == "event_msg" {
            let ev_type = payload.get("type").and_then(|v| v.as_str()).unwrap_or("");
            match ev_type {
                "task_started" => {
                    stats.latest_turn_started = true;
                    stats.terminal_status = None;
                }
                "task_complete" => {
                    stats.latest_turn_started = false;
                    stats.terminal_status = Some("completed".to_string());
                    stats.ended_at_secs = ts.or(stats.last_timestamp_secs);
                }
                "turn_aborted" => {
                    stats.latest_turn_started = false;
                    stats.terminal_status = Some("stopped".to_string());
                    stats.ended_at_secs = ts.or(stats.last_timestamp_secs);
                }
                "turn_failed" => {
                    stats.latest_turn_started = false;
                    stats.terminal_status = Some("failed".to_string());
                    stats.ended_at_secs = ts.or(stats.last_timestamp_secs);
                }
                "user_message" => {
                    if stats.first_prompt.is_none()
                        && let Some(msg) = payload.get("message").and_then(|v| v.as_str())
                    {
                        let trimmed = msg.trim();
                        if !trimmed.is_empty() {
                            stats.first_prompt_prefix = Some(prefix_chars(trimmed, 200));
                            stats.first_prompt = clean_first_line(trimmed);
                        }
                    }
                }
                "token_count" => {
                    if let Some(total) = payload
                        .get("info")
                        .and_then(|v| v.get("total_token_usage"))
                        .and_then(|v| v.as_object())
                    {
                        stats.input_tokens = value_u64(total.get("input_tokens"));
                        stats.output_tokens = value_u64(total.get("output_tokens"));
                    }
                }
                _ => {}
            }
        } else if entry_type == "response_item" {
            let item_type = payload.get("type").and_then(|v| v.as_str()).unwrap_or("");
            if item_type == "message"
                && payload.get("role").and_then(|v| v.as_str()) == Some("user")
                && stats.first_prompt.is_none()
            {
                if let Some(full) = payload.get("content").and_then(extract_full_text) {
                    let trimmed = full.trim();
                    if let Some(prompt) = clean_first_line(trimmed)
                        && !prompt.starts_with('<')
                        && !prompt.starts_with("# AGENTS.md")
                    {
                        stats.first_prompt_prefix = Some(prefix_chars(trimmed, 200));
                        stats.first_prompt = Some(prompt);
                    }
                }
            } else if item_type == "function_call" || item_type == "custom_tool_call" {
                let tool_name = payload
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Tool");
                let parsed_args: Option<Value> = match payload.get("arguments") {
                    Some(Value::String(s)) => serde_json::from_str::<Value>(s).ok(),
                    Some(v @ Value::Object(_)) => Some(v.clone()),
                    _ => None,
                };
                let args_map = parsed_args.as_ref().and_then(|v| v.as_object());
                stats.latest_tool_activity = Some(summarize_tool_call(tool_name, args_map));
            }
        }
    }
    stats
}

// MARK: - Cursor Subagents

pub fn parse_cursor_parent_task_calls(path: &Path) -> Vec<CursorParentTaskCall> {
    let Some(text) = read_text_bounded(path, 8 * 1024 * 1024) else {
        return Vec::new();
    };
    let mut calls = Vec::new();
    for line in text.split('\n') {
        if line.is_empty() || !line.contains("Task") {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let Some(blocks) = val
            .get("message")
            .and_then(|m| m.get("content"))
            .and_then(|c| c.as_array())
        else {
            continue;
        };
        for block in blocks {
            if block.get("type").and_then(|v| v.as_str()) != Some("tool_use") {
                continue;
            }
            let name = block.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let input = block.get("input").and_then(|v| v.as_object());
            let args = if name == "Task" || name == "Agent" {
                input
            } else if name == "CallDynamicTool"
                && input
                    .and_then(|m| m.get("toolName"))
                    .and_then(|v| v.as_str())
                    == Some("Task")
            {
                input
                    .and_then(|m| m.get("arguments"))
                    .and_then(|v| v.as_object())
            } else {
                None
            };
            let Some(args) = args else { continue };
            let prompt = args
                .get("prompt")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            let prefix = prefix_chars(prompt, 160);
            let desc = non_empty(args.get("description").and_then(|v| v.as_str()));
            let sub_type = non_empty(args.get("subagent_type").and_then(|v| v.as_str()))
                .or_else(|| non_empty(args.get("subagentType").and_then(|v| v.as_str())));
            calls.push(CursorParentTaskCall {
                subagent_type: sub_type,
                description: desc,
                prompt_prefix: prefix,
            });
        }
    }
    calls
}

pub fn parse_cursor_subagent_jsonl(path: &Path) -> CursorSubagentStats {
    let mut stats = CursorSubagentStats::default();
    let Some(text) = read_text_bounded(path, 4 * 1024 * 1024) else {
        return stats;
    };

    for line in text.split('\n') {
        if line.is_empty() {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let Some(obj) = val.as_object() else {
            continue;
        };
        if obj.get("type").and_then(|v| v.as_str()) == Some("turn_ended") {
            let raw_status = obj
                .get("status")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_lowercase();
            stats.turn_ended_status = Some(match raw_status.as_str() {
                "aborted" => "stopped".to_string(),
                "error" => "failed".to_string(),
                _ => "completed".to_string(),
            });
            continue;
        }
        let Some(role) = obj.get("role").and_then(|v| v.as_str()) else {
            continue;
        };
        let Some(message) = obj.get("message").and_then(|v| v.as_object()) else {
            continue;
        };

        if role == "user" {
            stats.turn_ended_status = None;
            if stats.query_prefix.is_empty()
                && let Some(raw_text) = message.get("content").and_then(extract_full_text)
            {
                if stats.parsed_start_secs.is_none() {
                    stats.parsed_start_secs = extract_cursor_timestamp_tag(&raw_text);
                }
                let stripped = strip_cursor_prompt_tags(&raw_text);
                stats.query_prefix = prefix_chars(&stripped, 200);
                stats.first_prompt_line = clean_first_line(&stripped);
            }
        } else if role == "assistant" {
            stats.turn_ended_status = None;
            if let Some(blocks) = message.get("content").and_then(|v| v.as_array()) {
                for block in blocks {
                    if block.get("type").and_then(|v| v.as_str()) == Some("tool_use") {
                        let tool_name = block
                            .get("name")
                            .and_then(|v| v.as_str())
                            .unwrap_or("Tool");
                        let tool_input = block.get("input").and_then(|v| v.as_object());
                        stats.latest_tool_activity = Some(summarize_tool_call(tool_name, tool_input));
                    }
                }
            }
        }
    }
    stats
}

/// Parses `<timestamp>Wednesday, Nov 25, 2026, 10:31 AM (UTC+8)</timestamp>` into Unix epoch seconds.
pub fn extract_cursor_timestamp_tag(text: &str) -> Option<f64> {
    let open = "<timestamp>";
    let close = "</timestamp>";
    let start = text.find(open)? + open.len();
    let end = text[start..].find(close)? + start;
    let raw = text[start..end].trim();

    let (date_part, offset_secs) = if let Some(utc_pos) = raw.find("(UTC") {
        let prefix = raw[..utc_pos].trim();
        let tz_part = raw[utc_pos + 4..]
            .trim_end_matches(')')
            .trim();
        let offset = parse_utc_offset_seconds(tz_part)?;
        (prefix, offset)
    } else {
        (raw, 0)
    };

    let naive = NaiveDateTime::parse_from_str(date_part, "%A, %b %e, %Y, %I:%M %p")
        .or_else(|_| NaiveDateTime::parse_from_str(date_part, "%A, %B %e, %Y, %I:%M %p"))
        .ok()?;
    let tz = FixedOffset::east_opt(offset_secs)?;
    let dt = tz.from_local_datetime(&naive).single()?;
    Some(dt.timestamp() as f64)
}

fn parse_utc_offset_seconds(raw: &str) -> Option<i32> {
    if raw.is_empty() {
        return Some(0);
    }
    let sign = if raw.starts_with('-') { -1 } else { 1 };
    let digits = raw.trim_start_matches(['+', '-']);
    if let Some((h, m)) = digits.split_once(':') {
        let hours: i32 = h.parse().ok()?;
        let mins: i32 = m.parse().ok()?;
        return Some(sign * (hours * 3600 + mins * 60));
    }
    if digits.len() == 4 {
        let hours: i32 = digits[..2].parse().ok()?;
        let mins: i32 = digits[2..].parse().ok()?;
        return Some(sign * (hours * 3600 + mins * 60));
    }
    let hours: i32 = digits.parse().ok()?;
    Some(sign * hours * 3600)
}

fn strip_cursor_prompt_tags(text: &str) -> String {
    if let Some(start) = text.find("<user_query>")
        && let Some(rel_end) = text[start + 12..].find("</user_query>")
    {
        return text[start + 12..start + 12 + rel_end].trim().to_string();
    }
    if let Some(end) = text.find("</timestamp>") {
        return text[end + 12..].trim().to_string();
    }
    text.trim().to_string()
}

// MARK: - Antigravity (`agy`) Subagents

pub fn agy_subagent_count(parent_session_id: &str, transcript_path: &Path) -> usize {
    let base_dir = agy_base_directory(transcript_path);
    let db_path = Path::new(&base_dir).join("conversation_summaries.db");
    let Some(conn) = crate::session_store::open_sqlite_readonly(&db_path) else {
        return 0;
    };
    let count: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM conversation_summaries WHERE parent_conversation_id = ?1;",
            [parent_session_id],
            |row| row.get(0),
        )
        .unwrap_or(0);
    count.max(0) as usize
}

pub fn parse_agy_invoke_subagent_metadata(path: &Path) -> HashMap<String, AgyInvokeSubagentMeta> {
    let Ok(text) = std::fs::read_to_string(path) else {
        return HashMap::new();
    };
    let mut result: HashMap<String, AgyInvokeSubagentMeta> = HashMap::new();
    let mut pending_queue: std::collections::VecDeque<Option<AgyInvokeSubagentMeta>> =
        std::collections::VecDeque::new();

    for line in text.split('\n') {
        if line.is_empty() {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let Some(obj) = val.as_object() else {
            continue;
        };
        let Some(entry_type) = obj.get("type").and_then(|v| v.as_str()) else {
            continue;
        };

        if entry_type == "PLANNER_RESPONSE"
            && let Some(calls) = obj.get("tool_calls").and_then(|v| v.as_array())
        {
            let ts = parse_timestamp_secs(obj.get("created_at"));
            for call in calls {
                if call.get("name").and_then(|v| v.as_str()) == Some("invoke_subagent")
                    && let Some(args) = call.get("args").and_then(|v| v.as_object())
                {
                    let unquote = |key: &str| -> Option<String> {
                        let raw = args.get(key)?.as_str()?;
                        if let Ok(Value::String(s)) = serde_json::from_str::<Value>(raw) {
                            Some(s)
                        } else {
                            Some(raw.to_string())
                        }
                    };
                    let prompt = prefix_chars(&unquote("Prompt").unwrap_or_default(), 160);
                    pending_queue.push_back(Some(AgyInvokeSubagentMeta {
                        role: unquote("Role"),
                        type_name: unquote("TypeName"),
                        prompt,
                        started_at_secs: ts,
                    }));
                } else {
                    pending_queue.push_back(None);
                }
            }
        } else if entry_type == "GENERIC" && !pending_queue.is_empty() {
            let Some(maybe_meta) = pending_queue.pop_front() else {
                continue;
            };
            let Some(meta) = maybe_meta else { continue };
            let Some(content) = obj.get("content").and_then(|v| v.as_str()) else {
                continue;
            };
            let Some(brace_start) = content.find('{') else {
                continue;
            };
            let Some(brace_end) = content.rfind('}') else {
                continue;
            };
            if brace_start >= brace_end {
                continue;
            }
            if let Ok(parsed) = serde_json::from_str::<Value>(&content[brace_start..=brace_end])
                && let Some(cid) = parsed
                    .get("conversationId")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
            {
                result.insert(cid.to_string(), meta);
            }
        }
    }
    result
}

fn agy_base_directory(transcript_path: &Path) -> String {
    let raw = transcript_path.to_string_lossy();
    if let Some(pos) = raw.find("/brain/") {
        return raw[..pos].to_string();
    }
    let home = std::env::var("HOME").unwrap_or_default();
    format!("{home}/.gemini/antigravity-cli")
}

// MARK: - Shared Helpers

fn summarize_tool_call(name: &str, input: Option<&serde_json::Map<String, Value>>) -> String {
    let Some(input) = input else {
        return name.to_string();
    };
    for key in [
        "description",
        "file_path",
        "path",
        "pattern",
        "command",
        "query",
        "url",
    ] {
        if let Some(value) = non_empty(input.get(key).and_then(|v| v.as_str())) {
            let compact = if key == "file_path" || key == "path" {
                Path::new(&value)
                    .file_name()
                    .and_then(|s| s.to_str())
                    .map(str::to_string)
                    .unwrap_or(value)
            } else {
                clean_first_line(&value).unwrap_or(value)
            };
            let verb = match name.to_lowercase().as_str() {
                "read" | "read_file" => "Reading",
                "grep" | "ripgrep" | "search" => "Searching",
                "glob" | "find" => "Finding",
                "edit" | "strreplace" | "write" | "apply_patch" => "Editing",
                "bash" | "shell" | "exec_command" => "Running",
                _ => name,
            };
            let text = format!("{verb} {compact}");
            if text.chars().count() > 80 {
                return format!("{}…", prefix_chars(&text, 79));
            }
            return text;
        }
    }
    name.to_string()
}

fn non_empty(value: Option<&str>) -> Option<String> {
    let trimmed = value?.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

fn clean_first_line(text: &str) -> Option<String> {
    let line = text
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())?;
    if line.chars().count() > 100 {
        Some(format!("{}…", prefix_chars(line, 99)))
    } else {
        Some(line.to_string())
    }
}

fn extract_full_text(content: &Value) -> Option<String> {
    if let Some(s) = content.as_str() {
        return Some(s.to_string());
    }
    if let Some(blocks) = content.as_array() {
        let mut texts = Vec::new();
        for block in blocks {
            let block_type = block.get("type").and_then(|v| v.as_str()).unwrap_or("");
            if matches!(block_type, "text" | "input_text" | "output_text")
                && let Some(t) = block.get("text").and_then(|v| v.as_str())
            {
                texts.push(t);
            }
        }
        if !texts.is_empty() {
            return Some(texts.join("\n"));
        }
    }
    None
}

fn value_u64(v: Option<&Value>) -> u64 {
    match v {
        Some(Value::Number(n)) => n
            .as_u64()
            .or_else(|| n.as_i64().map(|i| i.max(0) as u64))
            .or_else(|| n.as_f64().map(|f| f.max(0.0) as u64))
            .unwrap_or(0),
        _ => 0,
    }
}

fn prefix_chars(s: &str, max_chars: usize) -> String {
    s.chars().take(max_chars).collect()
}

fn read_text_bounded(path: &Path, max_bytes: usize) -> Option<String> {
    let mut file = File::open(path).ok()?;
    let mut buf = Vec::new();
    let mut handle = file.by_ref().take(max_bytes as u64);
    handle.read_to_end(&mut buf).ok()?;
    if buf.is_empty() {
        return None;
    }
    Some(String::from_utf8_lossy(&buf).into_owned())
}

// MARK: - Unified Disk Subagent Discovery & Quick Counts

const AGENT_RUNNING_THRESHOLD_SECS: f64 = 180.0;
const SUBAGENT_RECENT_ACTIVITY_SECS: f64 = 60.0;
const MAX_SUBAGENT_WALK_DEPTH: usize = 6;

/// One on-disk subagent discovered by `adeck-agent-core` across Claude, Codex,
/// TraeCli, Cursor, or Antigravity (`agy`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct DiscoveredSubagentNode {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_id: Option<String>,
    pub depth: i64,
    pub agent_type: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    pub description: String,
    /// `"running"`, `"completed"`, `"stopped"`, or `"failed"`.
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub started_at_secs: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_at_secs: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_activity_secs: Option<f64>,
    pub input_tokens: u64,
    pub output_tokens: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_tool_activity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transcript_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub initial_prompt_prefix: Option<String>,
}

fn now_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn file_mtime_secs(path: &Path) -> Option<f64> {
    fs::metadata(path)
        .ok()?
        .modified()
        .ok()?
        .duration_since(UNIX_EPOCH)
        .ok()
        .map(|d| d.as_secs_f64())
}

fn file_ctime_secs(path: &Path) -> Option<f64> {
    fs::metadata(path)
        .ok()?
        .created()
        .ok()?
        .duration_since(UNIX_EPOCH)
        .ok()
        .map(|d| d.as_secs_f64())
}

fn max_opt_f64(values: &[Option<f64>]) -> Option<f64> {
    let mut best: Option<f64> = None;
    for &v in values {
        if let Some(x) = v {
            best = Some(best.map_or(x, |b| b.max(x)));
        }
    }
    best
}

fn strip_agent_prefix(id: &str) -> String {
    id.strip_prefix("agent-").unwrap_or(id).to_string()
}

fn claude_subagents_dir(transcript_path: &Path) -> Option<PathBuf> {
    let raw = transcript_path.to_str()?;
    if raw.is_empty() {
        return None;
    }
    let base: String = if let Some(stripped) = raw.strip_suffix(".jsonl") {
        stripped.to_string()
    } else {
        transcript_path
            .with_extension("")
            .to_string_lossy()
            .into_owned()
    };
    Some(PathBuf::from(format!("{base}/subagents")))
}

fn cursor_subagents_dir(transcript_path: &Path) -> Option<PathBuf> {
    if transcript_path.as_os_str().is_empty() {
        return None;
    }
    Some(transcript_path.parent()?.join("subagents"))
}

/// Derives the Codex/TraeCli `sessions/` root directory from a rollout path
/// (or falls back to the provider's configured default sessions root).
pub fn codex_sessions_root(
    agent_id: &str,
    transcript_path: &Path,
    explicit_root: Option<&Path>,
) -> Option<PathBuf> {
    if let Some(root) = explicit_root.filter(|p| !p.as_os_str().is_empty()) {
        return Some(root.to_path_buf());
    }
    if !transcript_path.as_os_str().is_empty() {
        let mut acc = PathBuf::new();
        let mut matched_sessions: Option<PathBuf> = None;
        for comp in transcript_path.components() {
            acc.push(comp);
            if comp.as_os_str() == "sessions" {
                matched_sessions = Some(acc.clone());
            }
        }
        if let Some(root) = matched_sessions {
            return Some(root);
        }
        if let Some(parent) = transcript_path.parent().filter(|p| !p.as_os_str().is_empty()) {
            return Some(parent.to_path_buf());
        }
    }
    let home = std::env::var("HOME").ok().map(PathBuf::from)?;
    let canonical = crate::transcript_paths::canonical_transcript_provider(agent_id);
    if canonical == "traecli" {
        if let Ok(raw) = std::env::var("TRAE_CLI_HOME") {
            let trimmed = raw.trim();
            if !trimmed.is_empty() {
                let expanded = if trimmed == "~" {
                    home.clone()
                } else if let Some(rest) = trimmed.strip_prefix("~/") {
                    home.join(rest)
                } else {
                    PathBuf::from(trimmed)
                };
                return Some(expanded.join("sessions"));
            }
        }
        return Some(home.join(".trae/cli/sessions"));
    }
    if let Ok(raw) = std::env::var("CODEX_HOME") {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            let expanded = if trimmed == "~" {
                home.clone()
            } else if let Some(rest) = trimmed.strip_prefix("~/") {
                home.join(rest)
            } else {
                PathBuf::from(trimmed)
            };
            return Some(expanded.join("sessions"));
        }
    }
    Some(home.join(".codex/sessions"))
}

#[derive(Debug, Clone)]
struct CodexIndexedChild {
    meta: CodexRolloutSubagentMeta,
    transcript_path: PathBuf,
    last_modified_secs: f64,
}

fn collect_codex_descendants(
    parent_session_id: &str,
    sessions_root: &Path,
) -> Vec<CodexIndexedChild> {
    if parent_session_id.is_empty() || !sessions_root.is_dir() {
        return Vec::new();
    }
    let mut children_by_parent: HashMap<String, Vec<CodexIndexedChild>> = HashMap::new();
    let mut stack: Vec<(PathBuf, usize)> = vec![(sessions_root.to_path_buf(), 0)];
    while let Some((dir, depth)) = stack.pop() {
        if depth > MAX_SUBAGENT_WALK_DEPTH {
            continue;
        }
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if name.starts_with('.') {
                continue;
            }
            if path.is_dir() {
                stack.push((path, depth + 1));
            } else if name.ends_with(".jsonl")
                && let Some(meta) = parse_codex_rollout_subagent_meta_path(&path)
            {
                let mtime = file_mtime_secs(&path).unwrap_or(0.0);
                children_by_parent
                    .entry(meta.parent_thread_id.clone())
                    .or_default()
                    .push(CodexIndexedChild {
                        meta,
                        transcript_path: path,
                        last_modified_secs: mtime,
                    });
            }
        }
    }

    let mut visited: HashSet<String> = HashSet::new();
    visited.insert(parent_session_id.to_string());
    let mut queue: VecDeque<String> = VecDeque::new();
    queue.push_back(parent_session_id.to_string());
    let mut collected = Vec::new();

    while let Some(current) = queue.pop_front() {
        if let Some(children) = children_by_parent.get(&current) {
            for child in children {
                if visited.insert(child.meta.thread_id.clone()) {
                    queue.push_back(child.meta.thread_id.clone());
                    collected.push(child.clone());
                }
            }
        }
    }
    collected
}

/// Lightweight subagent count across Claude, Cursor, Codex, TraeCli, and Antigravity.
pub fn quick_subagent_count(
    agent_id: &str,
    parent_session_id: &str,
    transcript_path: &Path,
    sessions_root: Option<&Path>,
) -> usize {
    let canonical = crate::transcript_paths::canonical_transcript_provider(agent_id);
    match canonical.as_str() {
        "claude" => {
            let Some(dir) = claude_subagents_dir(transcript_path) else {
                return 0;
            };
            let Ok(entries) = fs::read_dir(dir) else {
                return 0;
            };
            let mut ids = HashSet::new();
            for entry in entries.flatten() {
                let Some(name) = entry.file_name().to_str().map(ToString::to_string) else {
                    continue;
                };
                if let Some(rest) = name.strip_prefix("agent-") {
                    if let Some(id) = rest.strip_suffix(".jsonl") {
                        ids.insert(id.to_string());
                    } else if let Some(id) = rest.strip_suffix(".meta.json") {
                        ids.insert(id.to_string());
                    }
                }
            }
            ids.len()
        }
        "cursor" => {
            let Some(dir) = cursor_subagents_dir(transcript_path) else {
                return 0;
            };
            let Ok(entries) = fs::read_dir(dir) else {
                return 0;
            };
            entries
                .flatten()
                .filter(|e| {
                    e.file_name()
                        .to_str()
                        .is_some_and(|n| n.ends_with(".jsonl"))
                })
                .count()
        }
        "codex" | "traecli" => {
            let Some(root) = codex_sessions_root(&canonical, transcript_path, sessions_root) else {
                return 0;
            };
            collect_codex_descendants(parent_session_id, &root).len()
        }
        "agy" => agy_subagent_count(parent_session_id, transcript_path),
        _ => 0,
    }
}

/// Discovers all on-disk subagent nodes for a session across Claude, Cursor,
/// Codex, TraeCli, and Antigravity (`agy`).
pub fn discover_subagent_nodes(
    agent_id: &str,
    parent_session_id: &str,
    transcript_path: &Path,
    sessions_root: Option<&Path>,
    store: &AgentSessionStore,
    registry: &AgentRegistry,
) -> Vec<DiscoveredSubagentNode> {
    let canonical = crate::transcript_paths::canonical_transcript_provider(agent_id);
    match canonical.as_str() {
        "claude" => discover_claude_subagents(transcript_path),
        "cursor" => discover_cursor_subagents(transcript_path),
        "codex" | "traecli" => {
            let Some(root) = codex_sessions_root(&canonical, transcript_path, sessions_root) else {
                return Vec::new();
            };
            discover_codex_subagents(parent_session_id, &root)
        }
        "agy" => discover_agy_subagents(parent_session_id, transcript_path, store, registry),
        _ => Vec::new(),
    }
}

fn discover_claude_subagents(transcript_path: &Path) -> Vec<DiscoveredSubagentNode> {
    let Some(dir) = claude_subagents_dir(transcript_path) else {
        return Vec::new();
    };
    let Ok(entries) = fs::read_dir(&dir) else {
        return Vec::new();
    };

    let mut ids: HashSet<String> = HashSet::new();
    for entry in entries.flatten() {
        let Some(name) = entry.file_name().to_str().map(ToString::to_string) else {
            continue;
        };
        if let Some(rest) = name.strip_prefix("agent-") {
            if let Some(id) = rest.strip_suffix(".jsonl") {
                ids.insert(id.to_string());
            } else if let Some(id) = rest.strip_suffix(".meta.json") {
                ids.insert(id.to_string());
            }
        }
    }

    let now = now_secs();
    let mut nodes = Vec::with_capacity(ids.len());
    for id in ids {
        let meta_path = dir.join(format!("agent-{id}.meta.json"));
        let jsonl_path = dir.join(format!("agent-{id}.jsonl"));
        let meta = parse_claude_subagent_meta(&meta_path);
        let has_jsonl = jsonl_path.is_file();
        let stats = if has_jsonl {
            Some(parse_claude_subagent_jsonl_stats(&jsonl_path))
        } else {
            None
        };
        let file_mtime = file_mtime_secs(&jsonl_path).or_else(|| file_mtime_secs(&meta_path));

        let status = if meta.as_ref().is_some_and(|m| m.stopped_by_user) {
            "stopped"
        } else if meta.as_ref().is_some_and(|m| m.finished)
            || stats.as_ref().is_some_and(|s| s.saw_end_turn)
        {
            "completed"
        } else if file_mtime.is_some_and(|m| (now - m) <= SUBAGENT_RECENT_ACTIVITY_SECS) {
            "running"
        } else {
            "completed"
        };

        let started_at_secs = stats
            .as_ref()
            .and_then(|s| s.first_timestamp_secs)
            .or(file_mtime);
        let last_timestamp_secs = stats.as_ref().and_then(|s| s.last_timestamp_secs);
        let last_activity_secs = max_opt_f64(&[last_timestamp_secs, file_mtime]);
        let ended_at_secs = if status == "running" {
            None
        } else {
            last_timestamp_secs.or(file_mtime)
        };

        let agent_type = meta
            .as_ref()
            .and_then(|m| m.agent_type.clone())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "Agent".to_string());
        let description = meta
            .as_ref()
            .and_then(|m| non_empty(m.description.as_deref()))
            .or_else(|| stats.as_ref().and_then(|s| non_empty(s.first_prompt.as_deref())))
            .unwrap_or_default();
        let parent_id = meta
            .as_ref()
            .and_then(|m| non_empty(m.parent_agent_id.as_deref()))
            .map(|p| strip_agent_prefix(&p));

        nodes.push(DiscoveredSubagentNode {
            id,
            parent_id,
            depth: meta.as_ref().and_then(|m| m.spawn_depth).unwrap_or(1).max(1),
            agent_type,
            name: meta.as_ref().and_then(|m| non_empty(m.name.as_deref())),
            description,
            status: status.to_string(),
            started_at_secs,
            ended_at_secs,
            last_activity_secs,
            input_tokens: stats.as_ref().map_or(0, |s| s.input_tokens),
            output_tokens: stats.as_ref().map_or(0, |s| s.output_tokens),
            latest_tool_activity: stats.as_ref().and_then(|s| s.latest_tool_activity.clone()),
            transcript_path: has_jsonl.then(|| jsonl_path.to_string_lossy().into_owned()),
            initial_prompt_prefix: stats
                .as_ref()
                .and_then(|s| non_empty(s.first_prompt_prefix.as_deref())),
        });
    }
    nodes
}

fn discover_codex_subagents(
    parent_session_id: &str,
    sessions_root: &Path,
) -> Vec<DiscoveredSubagentNode> {
    let descendants = collect_codex_descendants(parent_session_id, sessions_root);
    let now = now_secs();
    let mut nodes = Vec::with_capacity(descendants.len());

    for child in descendants {
        let stats = parse_codex_rollout_stats(&child.transcript_path);
        let status = if let Some(ref terminal) = stats.terminal_status {
            terminal.as_str()
        } else if stats.latest_turn_started
            && (now - child.last_modified_secs) <= SUBAGENT_RECENT_ACTIVITY_SECS
        {
            "running"
        } else {
            "completed"
        };

        let started_at_secs = stats
            .first_timestamp_secs
            .or(Some(child.last_modified_secs));
        let last_activity_secs =
            max_opt_f64(&[stats.last_timestamp_secs, Some(child.last_modified_secs)]);
        let ended_at_secs = if status == "running" {
            None
        } else {
            stats
                .ended_at_secs
                .or(stats.last_timestamp_secs)
                .or(last_activity_secs)
        };

        let parent_id = if child.meta.parent_thread_id == parent_session_id {
            None
        } else {
            Some(child.meta.parent_thread_id.clone())
        };

        nodes.push(DiscoveredSubagentNode {
            id: child.meta.thread_id,
            parent_id,
            depth: child.meta.depth.max(1),
            agent_type: non_empty(child.meta.agent_role.as_deref())
                .unwrap_or_else(|| "subagent".to_string()),
            name: non_empty(child.meta.agent_nickname.as_deref()),
            description: non_empty(stats.first_prompt.as_deref()).unwrap_or_default(),
            status: status.to_string(),
            started_at_secs,
            ended_at_secs,
            last_activity_secs,
            input_tokens: stats.input_tokens,
            output_tokens: stats.output_tokens,
            latest_tool_activity: stats.latest_tool_activity,
            transcript_path: Some(child.transcript_path.to_string_lossy().into_owned()),
            initial_prompt_prefix: non_empty(stats.first_prompt_prefix.as_deref()),
        });
    }
    nodes
}

fn match_cursor_task_call<'a>(
    user_query_prefix: &str,
    calls: &'a [CursorParentTaskCall],
) -> Option<&'a CursorParentTaskCall> {
    let normalized = user_query_prefix.trim();
    if normalized.chars().count() < 16 {
        return None;
    }
    let probe = prefix_chars(normalized, 80);
    calls.iter().find(|call| {
        if call.prompt_prefix.is_empty() {
            return false;
        }
        let call_probe = prefix_chars(&call.prompt_prefix, 80);
        call.prompt_prefix.starts_with(&probe) || normalized.starts_with(&call_probe)
    })
}

fn discover_cursor_subagents(transcript_path: &Path) -> Vec<DiscoveredSubagentNode> {
    let Some(dir) = cursor_subagents_dir(transcript_path) else {
        return Vec::new();
    };
    let Ok(entries) = fs::read_dir(&dir) else {
        return Vec::new();
    };

    let parent_tasks = parse_cursor_parent_task_calls(transcript_path);
    let now = now_secs();
    let mut nodes = Vec::new();

    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let Some(id) = name.strip_suffix(".jsonl") else {
            continue;
        };
        let mtime = file_mtime_secs(&path);
        let ctime = file_ctime_secs(&path);
        let stats = parse_cursor_subagent_jsonl(&path);
        let matched = match_cursor_task_call(&stats.query_prefix, &parent_tasks);

        let status = if let Some(ref s) = stats.turn_ended_status {
            match s.as_str() {
                "stopped" => "stopped",
                "failed" => "failed",
                _ => "completed",
            }
        } else if mtime.is_some_and(|m| (now - m) <= SUBAGENT_RECENT_ACTIVITY_SECS) {
            "running"
        } else {
            "completed"
        };

        let started_at_secs = stats.parsed_start_secs.or(ctime).or(mtime);
        let ended_at_secs = if status == "running" { None } else { mtime };
        let agent_type = matched
            .and_then(|t| non_empty(t.subagent_type.as_deref()))
            .unwrap_or_else(|| "Subagent".to_string());
        let description = matched
            .and_then(|t| non_empty(t.description.as_deref()))
            .or_else(|| non_empty(stats.first_prompt_line.as_deref()))
            .unwrap_or_default();

        nodes.push(DiscoveredSubagentNode {
            id: id.to_string(),
            parent_id: None,
            depth: 1,
            agent_type,
            name: None,
            description,
            status: status.to_string(),
            started_at_secs,
            ended_at_secs,
            last_activity_secs: mtime,
            input_tokens: 0,
            output_tokens: 0,
            latest_tool_activity: stats.latest_tool_activity,
            transcript_path: Some(path.to_string_lossy().into_owned()),
            initial_prompt_prefix: non_empty(Some(&stats.query_prefix)),
        });
    }
    nodes
}

fn discover_agy_subagents(
    parent_session_id: &str,
    transcript_path: &Path,
    store: &AgentSessionStore,
    registry: &AgentRegistry,
) -> Vec<DiscoveredSubagentNode> {
    let base_dir = PathBuf::from(agy_base_directory(transcript_path));
    let db_path = base_dir.join("conversation_summaries.db");
    let Some(all_rows) = store.antigravity_all_summaries(&db_path) else {
        return Vec::new();
    };
    let invoke_meta = if transcript_path.as_os_str().is_empty() {
        HashMap::new()
    } else {
        parse_agy_invoke_subagent_metadata(transcript_path)
    };

    let mut rows_by_parent: HashMap<String, Vec<&crate::session_store::AntigravitySummaryRow>> =
        HashMap::new();
    for row in &all_rows {
        if !row.parent_conversation_id.is_empty() {
            rows_by_parent
                .entry(row.parent_conversation_id.clone())
                .or_default()
                .push(row);
        }
    }

    let now = now_secs();
    let mut visited: HashSet<String> = HashSet::new();
    visited.insert(parent_session_id.to_string());
    let mut queue: VecDeque<(String, i64)> = VecDeque::new();
    queue.push_back((parent_session_id.to_string(), 1));
    let mut nodes = Vec::new();

    while let Some((current_parent, depth)) = queue.pop_front() {
        if depth > 4 {
            continue;
        }
        let Some(children) = rows_by_parent.get(&current_parent) else {
            continue;
        };
        for row in children {
            if !visited.insert(row.conversation_id.clone()) {
                continue;
            }
            let child_logs_dir = base_dir
                .join("brain")
                .join(&row.conversation_id)
                .join(".system_generated/logs");
            let child_transcript =
                crate::transcript_paths::preferred_agy_transcript_path(&child_logs_dir);
            let exists = child_transcript.is_file();
            let mtime = if exists {
                file_mtime_secs(&child_transcript)
            } else {
                None
            };
            let usage = if exists {
                registry.parse_token_usage("agy", &child_transcript)
            } else {
                None
            };
            let meta = invoke_meta.get(&row.conversation_id);
            let effective_mtime = mtime.or(row.last_modified_secs);
            let status = if row.status.as_deref() == Some("CASCADE_RUN_STATUS_RUNNING")
                && effective_mtime.is_some_and(|m| (now - m) < AGENT_RUNNING_THRESHOLD_SECS)
            {
                "running"
            } else {
                "completed"
            };

            let title = non_empty(row.title.as_deref())
                .or_else(|| meta.and_then(|m| non_empty(m.role.as_deref())))
                .or_else(|| non_empty(Some(&row.agent_name)));
            let agent_type = non_empty(Some(&row.agent_name))
                .or_else(|| meta.and_then(|m| non_empty(m.type_name.as_deref())))
                .unwrap_or_else(|| "subagent".to_string());
            let description = meta
                .map(|m| m.prompt.clone())
                .filter(|s| !s.trim().is_empty())
                .or_else(|| row.preview.clone())
                .unwrap_or_default();

            let parent_id = if current_parent == parent_session_id {
                None
            } else {
                Some(current_parent.clone())
            };

            nodes.push(DiscoveredSubagentNode {
                id: row.conversation_id.clone(),
                parent_id,
                depth,
                agent_type,
                name: title,
                description,
                status: status.to_string(),
                started_at_secs: meta.and_then(|m| m.started_at_secs),
                ended_at_secs: if status == "running" {
                    None
                } else {
                    effective_mtime
                },
                last_activity_secs: effective_mtime,
                input_tokens: usage.as_ref().map_or(0, |u| u.input_tokens),
                output_tokens: usage.as_ref().map_or(0, |u| u.output_tokens),
                latest_tool_activity: None,
                transcript_path: exists.then(|| child_transcript.to_string_lossy().into_owned()),
                initial_prompt_prefix: meta.map(|m| m.prompt.clone()),
            });

            queue.push_back((row.conversation_id.clone(), depth + 1));
        }
    }
    nodes
}

#[cfg(test)]
mod discovery_tests {
    use super::*;

    #[test]
    fn discovers_claude_codex_and_cursor_subagent_trees() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-subagent-disc-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp);

        // 1. Claude nested subagents
        let claude_root = tmp.join("claude");
        let claude_sub = claude_root.join("sess-1/subagents");
        fs::create_dir_all(&claude_sub).unwrap();
        let claude_parent = claude_root.join("sess-1.jsonl");
        fs::write(&claude_parent, "{}\n").unwrap();
        fs::write(
            claude_sub.join("agent-dev1.meta.json"),
            r#"{"agentType":"dev","name":"dev1","description":"Build","spawnDepth":1,"finished":true}"#,
        )
        .unwrap();
        fs::write(
            claude_sub.join("agent-dev1.jsonl"),
            "{\"timestamp\":\"2026-12-03T10:00:00Z\",\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"usage\":{\"input_tokens\":50,\"output_tokens\":20}}}\n",
        )
        .unwrap();

        assert_eq!(quick_subagent_count("claude", "sess-1", &claude_parent, None), 1);
        let store = AgentSessionStore::new();
        let reg = AgentRegistry::load_embedded().unwrap();
        let claude_nodes = discover_subagent_nodes("claude", "sess-1", &claude_parent, None, &store, &reg);
        assert_eq!(claude_nodes.len(), 1);
        assert_eq!(claude_nodes[0].id, "dev1");
        assert_eq!(claude_nodes[0].input_tokens, 50);

        // 2. Codex multi-level rollout descendants
        let codex_root = tmp.join("codex/sessions");
        fs::create_dir_all(&codex_root).unwrap();
        let p_id = "019d61d5-1111-7000-8000-000000000001";
        let c_id = "019d61d5-2222-7000-8000-000000000002";
        let p_file = codex_root.join(format!("rollout-2026-12-03T10-00-00-{p_id}.jsonl"));
        let c_file = codex_root.join(format!("rollout-2026-12-03T10-00-10-{c_id}.jsonl"));
        fs::write(
            &p_file,
            format!("{{\"type\":\"session_meta\",\"payload\":{{\"id\":\"{p_id}\",\"source\":\"cli\"}}}}\n"),
        )
        .unwrap();
        fs::write(
            &c_file,
            format!(
                "{{\"timestamp\":\"2026-12-03T10:00:10Z\",\"type\":\"session_meta\",\"payload\":{{\"id\":\"{c_id}\",\"source\":{{\"subagent\":{{\"thread_spawn\":{{\"parent_thread_id\":\"{p_id}\",\"depth\":1,\"agent_nickname\":\"Planck\",\"agent_role\":\"explorer\"}}}}}}}}}}\n{{\"timestamp\":\"2026-12-03T10:00:15Z\",\"type\":\"event_msg\",\"payload\":{{\"type\":\"task_complete\"}}}}\n"
            ),
        )
        .unwrap();
        assert_eq!(quick_subagent_count("codex", p_id, &p_file, None), 1);
        let codex_nodes = discover_subagent_nodes("codex", p_id, &p_file, None, &store, &reg);
        assert_eq!(codex_nodes.len(), 1);
        assert_eq!(codex_nodes[0].id, c_id);
        assert_eq!(codex_nodes[0].parent_id, None);
        assert_eq!(codex_nodes[0].name.as_deref(), Some("Planck"));
        assert_eq!(codex_nodes[0].status, "completed");

        let _ = fs::remove_dir_all(&tmp);
    }
}
