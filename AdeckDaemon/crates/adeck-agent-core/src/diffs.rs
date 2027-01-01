use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};

use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};

use crate::cursor_store;
use crate::driver::{json_non_empty_str, parse_timestamp_secs};
use crate::prompt_helpers::{
    claude_prompt_turn_id, has_prompt_text, is_claude_subagent_transcript_path,
};
use crate::tools::decode_agy_tool_args;

const MAX_PATCH_BYTES: usize = 512 * 1024;
const MAX_MYERS_LINES: usize = 4_000;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CodeDiffRecord {
    pub id: String,
    pub tool_name: String,
    pub file_path: String,
    pub patch: String,
    pub additions: usize,
    pub deletions: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp_secs: Option<f64>,
}

pub fn parse_diffs(agent_id: &str, path: &Path) -> Vec<CodeDiffRecord> {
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

// MARK: - Codex / TraeCli

pub fn parse_codex(path: &Path) -> Vec<CodeDiffRecord> {
    struct PendingApplyPatch {
        id: String,
        tool_name: String,
        patch_text: String,
        turn_id: Option<String>,
        timestamp: Option<f64>,
        failed: bool,
    }

    let markers = [
        "turn_context",
        "FileChange",
        "apply_patch",
        "history_mutation",
        "call_output",
    ];
    let mut active_turn_id: Option<String> = None;
    let mut file_change_diffs: Vec<CodeDiffRecord> = Vec::new();
    let mut turns_with_file_change: HashSet<String> = HashSet::new();
    let mut saw_any_file_change = false;
    let mut pending_patches: Vec<PendingApplyPatch> = Vec::new();
    let mut pending_index_by_call_id: HashMap<String, usize> = HashMap::new();
    let mut event_seq = 0usize;

    for_each_json_line(path, &markers, |json| {
        let typ = json.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if typ == "turn_context" {
            if let Some(tid) = json
                .get("payload")
                .and_then(|p| json_non_empty_str(p, &["turn_id"]))
            {
                active_turn_id = Some(tid.to_string());
            }
            return;
        }
        let timestamp = parse_timestamp_secs(json.get("timestamp"));

        if typ == "event_msg"
            && let Some(payload) = json.get("payload")
            && payload.get("type").and_then(|v| v.as_str()) == Some("item_completed")
            && let Some(item) = payload.get("item")
            && item.get("type").and_then(|v| v.as_str()) == Some("FileChange")
        {
            if item
                .get("status")
                .and_then(|v| v.as_str())
                .is_some_and(|s| s.eq_ignore_ascii_case("failed"))
            {
                return;
            }
            let turn_id = json_non_empty_str(payload, &["turn_id"])
                .map(ToString::to_string)
                .or_else(|| active_turn_id.clone());
            let item_id = json_non_empty_str(item, &["id"])
                .map(ToString::to_string)
                .unwrap_or_else(|| format!("file-change-{event_seq}"));
            event_seq += 1;
            let Some(changes) = item.get("changes").and_then(|v| v.as_object()) else {
                return;
            };
            let extracted = codex_file_change_diffs(changes, &item_id, turn_id.as_deref(), timestamp);
            if !extracted.is_empty() {
                saw_any_file_change = true;
                if let Some(ref tid) = turn_id {
                    turns_with_file_change.insert(tid.clone());
                }
                file_change_diffs.extend(extracted);
            }
            return;
        }

        let items: Vec<&serde_json::Value> = if typ == "response_item" {
            json.get("payload").into_iter().collect()
        } else if typ == "history_mutation"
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
                active_turn_id = Some(tid.to_string());
            }
            json.get("payload")
                .and_then(|p| p.get("items"))
                .and_then(|v| v.as_array())
                .map(|a| a.iter().collect())
                .unwrap_or_default()
        } else {
            return;
        };

        for payload in items {
            let ptype = payload.get("type").and_then(|v| v.as_str()).unwrap_or("");
            match ptype {
                "custom_tool_call" | "function_call" => {
                    let name = json_non_empty_str(payload, &["name", "tool_name"]).unwrap_or("");
                    if name != "apply_patch" {
                        continue;
                    }
                    let Some(patch_text) = extract_patch_text(
                        payload.get("input").or_else(|| payload.get("arguments")),
                    ) else {
                        continue;
                    };
                    if patch_text.is_empty() {
                        continue;
                    }
                    let call_id = json_non_empty_str(payload, &["call_id", "id"])
                        .map(ToString::to_string)
                        .unwrap_or_else(|| format!("apply-patch-{}", pending_patches.len()));
                    pending_index_by_call_id.insert(call_id.clone(), pending_patches.len());
                    pending_patches.push(PendingApplyPatch {
                        id: call_id,
                        tool_name: name.to_string(),
                        patch_text,
                        turn_id: active_turn_id.clone(),
                        timestamp,
                        failed: false,
                    });
                }
                "custom_tool_call_output" | "function_call_output" => {
                    if let Some(call_id) = json_non_empty_str(payload, &["call_id", "id"])
                        && let Some(&idx) = pending_index_by_call_id.get(call_id)
                        && diff_output_indicates_failure(
                            payload
                                .get("output")
                                .or_else(|| payload.get("result"))
                                .or_else(|| payload.get("content")),
                        )
                    {
                        pending_patches[idx].failed = true;
                    }
                }
                _ => {}
            }
        }
    });

    let mut result = file_change_diffs;
    for pending in pending_patches.into_iter().filter(|p| !p.failed) {
        if let Some(ref tid) = pending.turn_id {
            if turns_with_file_change.contains(tid) {
                continue;
            }
        } else if saw_any_file_change {
            continue;
        }
        result.extend(parse_codex_apply_patch(
            &pending.patch_text,
            &pending.id,
            &pending.tool_name,
            pending.turn_id.as_deref(),
            pending.timestamp,
        ));
    }
    result
}

fn codex_file_change_diffs(
    changes: &serde_json::Map<String, serde_json::Value>,
    item_id: &str,
    turn_id: Option<&str>,
    timestamp: Option<f64>,
) -> Vec<CodeDiffRecord> {
    let mut keys: Vec<&String> = changes.keys().collect();
    keys.sort();
    let mut diffs = Vec::new();
    for path in keys {
        let Some(change) = changes.get(path) else {
            continue;
        };
        let change_type = change
            .get("type")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let diff_id = format!("{item_id}:{path}");
        match change_type.as_str() {
            "update" => {
                let Some(raw_diff) = change
                    .get("unified_diff")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
                else {
                    continue;
                };
                let target_path = json_non_empty_str(change, &["move_path"]).unwrap_or(path);
                let full_patch = wrap_unified_diff(raw_diff, path, target_path);
                diffs.push(make_diff(
                    diff_id,
                    "apply_patch",
                    target_path,
                    &full_patch,
                    turn_id,
                    timestamp,
                ));
            }
            "add" => {
                let content = change.get("content").and_then(|v| v.as_str()).unwrap_or("");
                let full_patch = added_file_patch(path, content);
                diffs.push(make_diff(
                    diff_id,
                    "apply_patch",
                    path,
                    &full_patch,
                    turn_id,
                    timestamp,
                ));
            }
            "delete" => {
                let content = change.get("content").and_then(|v| v.as_str()).unwrap_or("");
                let full_patch = deleted_file_patch(path, content);
                diffs.push(make_diff(
                    diff_id,
                    "apply_patch",
                    path,
                    &full_patch,
                    turn_id,
                    timestamp,
                ));
            }
            _ => {}
        }
    }
    diffs
}

// MARK: - Cursor & Claude

pub fn parse_cursor(path: &Path) -> Vec<CodeDiffRecord> {
    let path_str = path.to_string_lossy();
    let Some(store_messages) = cursor_store::load_messages_for_transcript(&path_str) else {
        return parse_claude_like(path, true);
    };
    if store_messages.is_empty() {
        return parse_claude_like(path, true);
    }

    let mut diffs = Vec::new();
    let mut active_turn_id: Option<String> = None;
    let mut turn_index = 0usize;
    let mut seq = 0usize;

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
                for block in blocks {
                    let btype = block.get("type").and_then(|v| v.as_str()).unwrap_or("");
                    if btype != "tool-call" && btype != "tool_use" {
                        continue;
                    }
                    let Some(raw_name) = json_non_empty_str(block, &["toolName", "name"]) else {
                        continue;
                    };
                    let Some(raw_input) =
                        dictionary_input(block.get("args").or_else(|| block.get("input")))
                    else {
                        continue;
                    };
                    let (resolved_name, resolved_input) =
                        resolve_edit_tool_call(raw_name, &raw_input);
                    let id = json_non_empty_str(block, &["toolCallId", "id"])
                        .map(ToString::to_string)
                        .unwrap_or_else(|| format!("cursor-tool-{seq}"));
                    seq += 1;
                    diffs.extend(diffs_from_edit_tool_input(
                        &resolved_name,
                        &resolved_input,
                        &id,
                        active_turn_id.as_deref(),
                        None,
                    ));
                }
            }
            _ => {}
        }
    }
    diffs
}

pub fn parse_claude_like(path: &Path, is_cursor: bool) -> Vec<CodeDiffRecord> {
    struct PendingToolCall {
        id: String,
        name: String,
        input: serde_json::Value,
        turn_id: Option<String>,
        timestamp: Option<f64>,
    }

    let mut diffs = Vec::new();
    let mut pending_by_id: HashMap<String, PendingToolCall> = HashMap::new();
    let mut emitted_tool_ids: HashSet<String> = HashSet::new();
    let mut active_prompt_id: Option<String> = None;
    let include_sidechain = !is_cursor && is_claude_subagent_transcript_path(path);
    let mut cursor_turn_index = 0usize;
    let mut seq = 0usize;

    for_each_json_line(path, &[], |json| {
        let timestamp = parse_timestamp_secs(json.get("timestamp"));
        if !is_cursor
            && let Some(prompt_id) = claude_prompt_turn_id(json, include_sidechain)
        {
            active_prompt_id = Some(prompt_id);
        }
        let Some(message) = json.get("message") else {
            return;
        };
        if is_cursor {
            let role = json
                .get("role")
                .or_else(|| json.get("type"))
                .and_then(|v| v.as_str());
            if role == Some("user") && has_prompt_text(message.get("content")) {
                cursor_turn_index += 1;
                active_prompt_id = json_non_empty_str(json, &["promptId", "uuid"])
                    .map(ToString::to_string)
                    .or_else(|| Some(format!("cursor-turn-{cursor_turn_index}")));
            }
        }
        let Some(blocks) = message.get("content").and_then(|v| v.as_array()) else {
            return;
        };
        let tool_use_result = json.get("toolUseResult");
        let line_turn_id = json_non_empty_str(json, &["promptId"]).map(ToString::to_string);

        for block in blocks {
            let btype = block.get("type").and_then(|v| v.as_str()).unwrap_or("");
            match btype {
                "tool_use" => {
                    let Some(raw_name) = json_non_empty_str(block, &["name"]) else {
                        continue;
                    };
                    let Some(raw_input) = dictionary_input(block.get("input")) else {
                        continue;
                    };
                    let (resolved_name, resolved_input) =
                        resolve_edit_tool_call(raw_name, &raw_input);
                    let id = json_non_empty_str(block, &["id"])
                        .map(ToString::to_string)
                        .unwrap_or_else(|| format!("tool-{seq}"));
                    seq += 1;

                    if is_cursor {
                        diffs.extend(diffs_from_edit_tool_input(
                            &resolved_name,
                            &resolved_input,
                            &id,
                            active_prompt_id.as_deref(),
                            timestamp,
                        ));
                    } else if is_edit_tool_name(&resolved_name) {
                        pending_by_id.insert(
                            id.clone(),
                            PendingToolCall {
                                id,
                                name: resolved_name,
                                input: resolved_input,
                                turn_id: active_prompt_id.clone(),
                                timestamp,
                            },
                        );
                    }
                }
                "tool_result" => {
                    if block.get("is_error").and_then(|v| v.as_bool()) == Some(true) {
                        continue;
                    }
                    let Some(tool_id) = json_non_empty_str(block, &["tool_use_id"]) else {
                        continue;
                    };
                    let pending = pending_by_id.get(tool_id);
                    let turn_id = line_turn_id
                        .clone()
                        .or_else(|| pending.and_then(|p| p.turn_id.clone()))
                        .or_else(|| active_prompt_id.clone());
                    let diff_ts = timestamp.or_else(|| pending.and_then(|p| p.timestamp));

                    if let Some(tur) = tool_use_result
                        && !emitted_tool_ids.contains(tool_id)
                        && let Some(diff) = diff_from_claude_tool_use_result(
                            tur,
                            tool_id,
                            pending.map(|p| p.name.as_str()).unwrap_or("Edit"),
                            turn_id.as_deref(),
                            diff_ts,
                        )
                    {
                        emitted_tool_ids.insert(tool_id.to_string());
                        diffs.push(diff);
                        continue;
                    }

                    if !emitted_tool_ids.contains(tool_id)
                        && let Some(pending) = pending
                    {
                        let extracted = diffs_from_edit_tool_input(
                            &pending.name,
                            &pending.input,
                            &pending.id,
                            turn_id.as_deref(),
                            diff_ts,
                        );
                        if !extracted.is_empty() {
                            emitted_tool_ids.insert(tool_id.to_string());
                            diffs.extend(extracted);
                        }
                    }
                }
                _ => {}
            }
        }
    });

    diffs
}

fn diff_from_claude_tool_use_result(
    result: &serde_json::Value,
    id: &str,
    tool_name: &str,
    turn_id: Option<&str>,
    timestamp: Option<f64>,
) -> Option<CodeDiffRecord> {
    let file_path = json_non_empty_str(result, &["filePath"])?;
    let result_type = result
        .get("type")
        .and_then(|v| v.as_str())
        .map(str::to_ascii_lowercase);

    if let Some(hunks) = result.get("structuredPatch").and_then(|v| v.as_array())
        && !hunks.is_empty()
    {
        let original_missing = result.get("originalFile").is_none_or(|v| v.is_null());
        let is_create = result_type.as_deref() == Some("create")
            || (original_missing
                && hunks
                    .iter()
                    .all(|h| h.get("oldLines").and_then(|v| v.as_i64()).unwrap_or(0) == 0));
        let mut patch_lines = vec![
            format!("diff --git a/{file_path} b/{file_path}"),
            format!(
                "--- {}",
                if is_create {
                    "/dev/null".to_string()
                } else {
                    format!("a/{file_path}")
                }
            ),
            format!("+++ b/{file_path}"),
        ];
        for hunk in hunks {
            let (Some(old_start), Some(old_lines), Some(new_start), Some(new_lines), Some(lines)) = (
                hunk.get("oldStart").and_then(|v| v.as_i64()),
                hunk.get("oldLines").and_then(|v| v.as_i64()),
                hunk.get("newStart").and_then(|v| v.as_i64()),
                hunk.get("newLines").and_then(|v| v.as_i64()),
                hunk.get("lines").and_then(|v| v.as_array()),
            ) else {
                continue;
            };
            patch_lines.push(format!("@@ -{old_start},{old_lines} +{new_start},{new_lines} @@"));
            for line in lines {
                if let Some(s) = line.as_str() {
                    patch_lines.push(s.to_string());
                }
            }
        }
        if patch_lines.len() > 3 {
            return Some(make_diff(
                id.to_string(),
                tool_name,
                file_path,
                &patch_lines.join("\n"),
                turn_id,
                timestamp,
            ));
        }
    }

    if result_type.as_deref() == Some("create")
        && let Some(content) = result.get("content").and_then(|v| v.as_str())
    {
        let patch = added_file_patch(file_path, content);
        return Some(make_diff(
            id.to_string(),
            tool_name,
            file_path,
            &patch,
            turn_id,
            timestamp,
        ));
    }

    if let (Some(old_str), Some(new_str)) = (
        result.get("oldString").and_then(|v| v.as_str()),
        result.get("newString").and_then(|v| v.as_str()),
    ) && let Some(patch) = unified_diff(file_path, old_str, new_str, 3)
    {
        return Some(make_diff(
            id.to_string(),
            tool_name,
            file_path,
            &patch,
            turn_id,
            timestamp,
        ));
    }
    None
}

// MARK: - Gemini / Agy / OpenCode

pub fn parse_gemini(path: &Path) -> Vec<CodeDiffRecord> {
    let Ok(data) = fs::read(path) else {
        return Vec::new();
    };
    let Ok(json) = serde_json::from_slice::<serde_json::Value>(&data) else {
        return Vec::new();
    };
    let Some(messages) = json.get("messages").and_then(|v| v.as_array()) else {
        return Vec::new();
    };

    struct PendingCall {
        id: String,
        name: String,
        raw_input: Option<serde_json::Value>,
        turn_id: Option<String>,
        timestamp: Option<f64>,
    }

    let mut active_turn_id: Option<String> = None;
    let mut pending_by_id: HashMap<String, PendingCall> = HashMap::new();
    let mut pending_order: Vec<String> = Vec::new();
    let mut diffs = Vec::new();

    for message in messages {
        if message
            .get("type")
            .and_then(|v| v.as_str())
            .is_some_and(|s| s.eq_ignore_ascii_case("user"))
        {
            active_turn_id = json_non_empty_str(message, &["id"]).map(ToString::to_string);
        }
        let timestamp = parse_timestamp_secs(message.get("timestamp"));
        let Some(blocks) = message.get("content").and_then(|v| v.as_array()) else {
            continue;
        };
        for block in blocks {
            if let Some(call) = block.get("functionCall")
                && let Some(name) = json_non_empty_str(call, &["name"])
                && (is_edit_tool_name(name) || name == "apply_patch")
            {
                let id = json_non_empty_str(call, &["id"])
                    .map(ToString::to_string)
                    .unwrap_or_else(|| format!("gemini-tool-{}", pending_order.len()));
                pending_order.push(id.clone());
                pending_by_id.insert(
                    id.clone(),
                    PendingCall {
                        id,
                        name: name.to_string(),
                        raw_input: call.get("args").cloned(),
                        turn_id: active_turn_id.clone(),
                        timestamp,
                    },
                );
            } else if let Some(resp) = block.get("functionResponse") {
                let id = json_non_empty_str(resp, &["id"])
                    .map(ToString::to_string)
                    .or_else(|| pending_order.last().cloned());
                if let Some(id) = id
                    && let Some(pending) = pending_by_id.remove(&id)
                    && !diff_output_indicates_failure(resp.get("response"))
                {
                    diffs.extend(diffs_from_any_edit_tool(
                        &pending.name,
                        pending.raw_input.as_ref(),
                        &pending.id,
                        pending.turn_id.as_deref(),
                        pending.timestamp,
                    ));
                }
            }
        }
    }
    diffs
}

pub fn parse_agy(path: &Path) -> Vec<CodeDiffRecord> {
    let Ok(text) = fs::read_to_string(path) else {
        return Vec::new();
    };
    struct PendingCall {
        id: String,
        name: String,
        raw_input: Option<serde_json::Value>,
        turn_id: Option<String>,
        timestamp: Option<f64>,
    }

    let mut full_cursor = crate::transcript_paths::AgyFullStepCursor::new(path);
    let mut diffs = Vec::new();
    let mut pending_queue: Vec<Option<PendingCall>> = Vec::new();
    let mut active_turn_id: Option<String> = None;
    let mut turn_index = 0usize;

    for line in text.split('\n') {
        if line.is_empty() {
            continue;
        }
        let Ok(json) = serde_json::from_str::<serde_json::Value>(line) else {
            continue;
        };
        let Some(typ) = json.get("type").and_then(|v| v.as_str()) else {
            continue;
        };
        let timestamp = parse_timestamp_secs(json.get("created_at"))
            .or_else(|| parse_timestamp_secs(json.get("timestamp")));
        match typ {
            "USER_INPUT" => {
                turn_index += 1;
                active_turn_id = json
                    .get("step_index")
                    .and_then(|v| v.as_i64())
                    .map(|idx| format!("agy-step-{idx}"))
                    .or_else(|| Some(format!("agy-turn-{turn_index}")));
                pending_queue.clear();
            }
            "PLANNER_RESPONSE" => {
                let Some(calls) = json.get("tool_calls").and_then(|v| v.as_array()) else {
                    continue;
                };
                let explicit_step_index = json.get("step_index").and_then(|v| v.as_i64());
                let step_index = explicit_step_index.unwrap_or(diffs.len() as i64);
                let tools_truncated =
                    crate::transcript_paths::json_has_truncated_field(&json, &["tool_calls"]);
                let has_edit_call = calls.iter().any(|call| {
                    json_non_empty_str(call, &["name"]).is_some_and(is_edit_tool_name)
                });
                let full_calls = if tools_truncated && has_edit_call {
                    explicit_step_index
                        .and_then(|idx| full_cursor.load_step(idx))
                        .and_then(|full| full.get("tool_calls").and_then(|v| v.as_array()).cloned())
                } else {
                    None
                };
                for (offset, call) in calls.iter().enumerate() {
                    let name = json_non_empty_str(call, &["name"]).unwrap_or("");
                    if is_edit_tool_name(name) {
                        let effective_call = full_calls
                            .as_ref()
                            .and_then(|arr| arr.get(offset))
                            .unwrap_or(call);
                        let decoded_args = decode_agy_tool_args(effective_call.get("args"));
                        pending_queue.push(Some(PendingCall {
                            id: format!("agy-diff-{step_index}-{offset}"),
                            name: name.to_string(),
                            raw_input: decoded_args,
                            turn_id: active_turn_id.clone(),
                            timestamp,
                        }));
                    } else {
                        pending_queue.push(None);
                    }
                }
            }
            "GENERIC" => {
                if pending_queue.is_empty() {
                    continue;
                }
                let Some(pending) = pending_queue.remove(0) else {
                    continue;
                };
                let status = json
                    .get("status")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_ascii_uppercase();
                if status == "ERROR"
                    || status == "FAILED"
                    || diff_output_indicates_failure(json.get("content"))
                {
                    continue;
                }
                diffs.extend(diffs_from_any_edit_tool(
                    &pending.name,
                    pending.raw_input.as_ref(),
                    &pending.id,
                    pending.turn_id.as_deref(),
                    pending.timestamp,
                ));
            }
            _ => {}
        }
    }
    diffs
}

pub fn parse_opencode(path: &Path) -> Vec<CodeDiffRecord> {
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
        "SELECT p.id, p.data, p.time_created \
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
    let mut diffs = Vec::new();
    while let Ok(Some(row)) = rows.next() {
        let Ok(id) = row.get::<_, String>(0) else {
            continue;
        };
        let Ok(raw_json) = row.get::<_, String>(1) else {
            continue;
        };
        let time_ms: i64 = row.get(2).unwrap_or(0);
        let Ok(json) = serde_json::from_str::<serde_json::Value>(&raw_json) else {
            continue;
        };
        let typ = json.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if typ != "tool" && typ != "tool_use" {
            continue;
        }
        let state = json.get("state");
        if state
            .and_then(|s| s.get("status"))
            .and_then(|v| v.as_str())
            .is_some_and(|s| s.eq_ignore_ascii_case("error"))
        {
            continue;
        }
        let tool_name = json_non_empty_str(&json, &["tool", "name"]).unwrap_or("Tool");
        let ts = if time_ms > 0 {
            Some(time_ms as f64 / 1000.0)
        } else {
            None
        };
        let metadata = state.and_then(|s| s.get("metadata"));
        let input = state.and_then(|s| s.get("input")).or_else(|| json.get("input"));
        let input_dict = dictionary_input(input);
        let filediff = metadata.and_then(|m| m.get("filediff"));

        if let Some(meta_diff) = metadata.and_then(|m| json_non_empty_str(m, &["diff"]))
            && let Some(file_path) = filediff
                .and_then(|f| json_non_empty_str(f, &["file"]))
                .or_else(|| {
                    input_dict
                        .as_ref()
                        .and_then(|d| json_non_empty_str(d, &["filePath", "file_path", "path"]))
                })
        {
            let patch = wrap_unified_diff(meta_diff, file_path, file_path);
            diffs.push(make_diff(id, tool_name, file_path, &patch, None, ts));
            continue;
        }

        if let Some(fd) = filediff
            && let Some(file_path) = json_non_empty_str(fd, &["file"])
            && let (Some(before), Some(after)) = (
                fd.get("before").and_then(|v| v.as_str()),
                fd.get("after").and_then(|v| v.as_str()),
            )
            && let Some(patch) = unified_diff(file_path, before, after, 3)
        {
            diffs.push(make_diff(id, tool_name, file_path, &patch, None, ts));
            continue;
        }

        diffs.extend(diffs_from_any_edit_tool(tool_name, input, &id, None, ts));
    }
    diffs
}

// MARK: - Codex apply_patch Format

pub fn parse_codex_apply_patch(
    patch_text: &str,
    id_prefix: &str,
    tool_name: &str,
    turn_id: Option<&str>,
    timestamp: Option<f64>,
) -> Vec<CodeDiffRecord> {
    let normalized = patch_text.replace("\r\n", "\n");
    let raw_lines: Vec<&str> = normalized.split('\n').collect();

    let mut index = raw_lines
        .iter()
        .position(|l| l.trim() == "*** Begin Patch")
        .map(|i| i + 1)
        .unwrap_or(0);

    let mut diffs = Vec::new();
    let mut file_index = 0usize;

    while index < raw_lines.len() {
        let line = raw_lines[index];
        if line == "*** End Patch" {
            break;
        }
        if let Some(rest) = line.strip_prefix("*** Add File: ") {
            let path = rest.trim();
            index += 1;
            let mut added_lines = Vec::new();
            while index < raw_lines.len() && !raw_lines[index].starts_with("*** ") {
                let body = raw_lines[index];
                if let Some(stripped) = body.strip_prefix('+') {
                    added_lines.push(stripped.to_string());
                } else if !body.is_empty() {
                    added_lines.push(body.to_string());
                }
                index += 1;
            }
            if !path.is_empty() {
                let patch = added_file_patch_lines(path, &added_lines);
                diffs.push(make_diff(
                    format!("{id_prefix}-{file_index}-{path}"),
                    tool_name,
                    path,
                    &patch,
                    turn_id,
                    timestamp,
                ));
                file_index += 1;
            }
            continue;
        }

        if let Some(rest) = line.strip_prefix("*** Delete File: ") {
            let path = rest.trim();
            index += 1;
            let mut deleted_lines = Vec::new();
            while index < raw_lines.len() && !raw_lines[index].starts_with("*** ") {
                if let Some(stripped) = raw_lines[index].strip_prefix('-') {
                    deleted_lines.push(stripped.to_string());
                }
                index += 1;
            }
            if !path.is_empty() {
                let patch = deleted_file_patch_lines(path, &deleted_lines);
                diffs.push(make_diff(
                    format!("{id_prefix}-{file_index}-{path}"),
                    tool_name,
                    path,
                    &patch,
                    turn_id,
                    timestamp,
                ));
                file_index += 1;
            }
            continue;
        }

        if let Some(rest) = line.strip_prefix("*** Update File: ") {
            let old_path = rest.trim();
            index += 1;
            let mut new_path = old_path;
            if index < raw_lines.len()
                && let Some(moved) = raw_lines[index].strip_prefix("*** Move to: ")
            {
                let moved = moved.trim();
                if !moved.is_empty() {
                    new_path = moved;
                }
                index += 1;
            }
            let mut section_lines = Vec::new();
            while index < raw_lines.len() {
                let next = raw_lines[index];
                if next == "*** End of File" {
                    index += 1;
                    continue;
                }
                if next.starts_with("*** ") {
                    break;
                }
                section_lines.push(next);
                index += 1;
            }
            if !old_path.is_empty()
                && let Some(patch) = normalize_codex_update_patch(&section_lines, old_path, new_path)
            {
                diffs.push(make_diff(
                    format!("{id_prefix}-{file_index}-{new_path}"),
                    tool_name,
                    new_path,
                    &patch,
                    turn_id,
                    timestamp,
                ));
                file_index += 1;
            }
            continue;
        }

        index += 1;
    }
    diffs
}

fn normalize_codex_update_patch(
    section_lines: &[&str],
    old_path: &str,
    new_path: &str,
) -> Option<String> {
    struct RawHunk {
        header: String,
        body: Vec<String>,
    }

    let mut hunks: Vec<RawHunk> = Vec::new();
    let mut current: Option<RawHunk> = None;

    for &line in section_lines {
        if line.starts_with("@@") {
            if let Some(existing) = current.take()
                && !existing.body.is_empty()
            {
                hunks.push(existing);
            }
            current = Some(RawHunk {
                header: line.to_string(),
                body: Vec::new(),
            });
        } else {
            let hunk = current.get_or_insert_with(|| RawHunk {
                header: "@@".to_string(),
                body: Vec::new(),
            });
            if line.is_empty() {
                hunk.body.push(" ".to_string());
            } else if line.starts_with(' ')
                || line.starts_with('+')
                || line.starts_with('-')
                || line.starts_with('\\')
            {
                hunk.body.push(line.to_string());
            } else {
                hunk.body.push(format!(" {line}"));
            }
        }
    }
    if let Some(existing) = current
        && !existing.body.is_empty()
    {
        hunks.push(existing);
    }
    if hunks.is_empty() {
        return None;
    }

    let mut output = vec![
        format!("diff --git a/{old_path} b/{new_path}"),
        format!("--- a/{old_path}"),
        format!("+++ b/{new_path}"),
    ];
    let mut synth_old = 1usize;
    let mut synth_new = 1usize;

    for hunk in hunks {
        if is_standard_unified_hunk_header(&hunk.header) {
            output.push(hunk.header);
        } else {
            let mut old_count = 0usize;
            let mut new_count = 0usize;
            for b in &hunk.body {
                match b.as_bytes().first().copied() {
                    Some(b'+') => new_count += 1,
                    Some(b'-') => old_count += 1,
                    Some(b'\\') => {}
                    _ => {
                        old_count += 1;
                        new_count += 1;
                    }
                }
            }
            let label = hunk.header.trim_start_matches('@').trim();
            let suffix = if label.is_empty() {
                String::new()
            } else {
                format!(" {label}")
            };
            output.push(format!(
                "@@ -{synth_old},{old_count} +{synth_new},{new_count} @@{suffix}"
            ));
            synth_old += old_count.max(1);
            synth_new += new_count.max(1);
        }
        output.extend(hunk.body);
    }

    Some(output.join("\n"))
}

fn is_standard_unified_hunk_header(line: &str) -> bool {
    if !line.starts_with("@@ ") {
        return false;
    }
    let fields: Vec<&str> = line.split_whitespace().collect();
    if fields.len() < 4 || fields[0] != "@@" {
        return false;
    }
    fields[1].starts_with('-') && fields[2].starts_with('+') && fields[3].starts_with("@@")
}

// MARK: - Edit Tool Normalization

fn is_edit_tool_name(name: &str) -> bool {
    matches!(
        name.to_ascii_lowercase().as_str(),
        "edit"
            | "edit_file"
            | "multiedit"
            | "multi_edit"
            | "strreplace"
            | "str_replace"
            | "str_replace_editor"
            | "write"
            | "write_file"
            | "write_to_file"
            | "create_file"
            | "delete"
            | "delete_file"
            | "remove_file"
            | "replace"
            | "replace_in_file"
            | "replace_file_content"
            | "multi_replace_file_content"
            | "patch"
            | "apply_patch"
    )
}

fn resolve_edit_tool_call(
    name: &str,
    input: &serde_json::Value,
) -> (String, serde_json::Value) {
    if !name.eq_ignore_ascii_case("calldynamictool") {
        return (name.to_string(), input.clone());
    }
    let Some(tool_name) = json_non_empty_str(input, &["toolName", "tool_name", "name"]) else {
        return (name.to_string(), input.clone());
    };
    let Some(arguments) = dictionary_input(input.get("arguments").or_else(|| input.get("input")))
    else {
        return (name.to_string(), input.clone());
    };
    let ns = input
        .get("namespace")
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_ascii_lowercase());
    if let Some(ref ns_str) = ns
        && !ns_str.is_empty()
        && ns_str != "cursor"
    {
        return (name.to_string(), input.clone());
    }
    (tool_name.to_string(), arguments)
}

fn diffs_from_any_edit_tool(
    name: &str,
    raw_input: Option<&serde_json::Value>,
    id_prefix: &str,
    turn_id: Option<&str>,
    timestamp: Option<f64>,
) -> Vec<CodeDiffRecord> {
    let lower = name.to_ascii_lowercase();
    if (lower == "apply_patch" || lower == "patch")
        && let Some(patch_text) = extract_patch_text(raw_input)
        && !patch_text.is_empty()
    {
        return parse_codex_apply_patch(&patch_text, id_prefix, name, turn_id, timestamp);
    }
    let Some(input) = dictionary_input(raw_input) else {
        return Vec::new();
    };
    diffs_from_edit_tool_input(name, &input, id_prefix, turn_id, timestamp)
}

fn diffs_from_edit_tool_input(
    name: &str,
    input: &serde_json::Value,
    id_prefix: &str,
    turn_id: Option<&str>,
    timestamp: Option<f64>,
) -> Vec<CodeDiffRecord> {
    let (name, input) = resolve_edit_tool_call(name, input);
    let lower = name.to_ascii_lowercase();
    if (lower == "apply_patch" || lower == "patch")
        && let Some(patch_text) = extract_patch_text(Some(&input))
        && !patch_text.is_empty()
    {
        return parse_codex_apply_patch(&patch_text, id_prefix, &name, turn_id, timestamp);
    }

    let Some(file_path) = json_non_empty_str(
        &input,
        &[
            "file_path",
            "filePath",
            "path",
            "Path",
            "target_file",
            "targetFile",
            "TargetFile",
        ],
    ) else {
        return Vec::new();
    };

    match lower.as_str() {
        "multiedit" | "multi_edit" | "multi_replace_file_content" => {
            let edits = input
                .get("edits")
                .or_else(|| input.get("Edits"))
                .or_else(|| input.get("ReplacementChunks"))
                .and_then(|v| v.as_array());
            let Some(edits) = edits else {
                return Vec::new();
            };
            let mut diffs = Vec::new();
            for (idx, edit) in edits.iter().enumerate() {
                if let (Some(old_text), Some(new_text)) = (
                    first_raw_str(
                        edit,
                        &["old_string", "oldString", "old_str", "Target", "TargetContent"],
                    ),
                    first_raw_str(
                        edit,
                        &[
                            "new_string",
                            "newString",
                            "new_str",
                            "Replacement",
                            "ReplacementContent",
                        ],
                    ),
                ) && let Some(patch) = unified_diff(file_path, old_text, new_text, 3)
                {
                    diffs.push(make_diff(
                        format!("{id_prefix}-{idx}-{file_path}"),
                        &name,
                        file_path,
                        &patch,
                        turn_id,
                        timestamp,
                    ));
                }
            }
            diffs
        }
        "write" | "write_file" | "write_to_file" | "create_file" => {
            let Some(content) = first_raw_str(
                &input,
                &["content", "Content", "CodeContent", "contents", "text", "file_text"],
            ) else {
                return Vec::new();
            };
            let patch = added_file_patch(file_path, content);
            vec![make_diff(
                format!("{id_prefix}-{file_path}"),
                &name,
                file_path,
                &patch,
                turn_id,
                timestamp,
            )]
        }
        "delete" | "delete_file" | "remove_file" => {
            let patch = deleted_file_patch_lines(file_path, &[]);
            vec![make_diff(
                format!("{id_prefix}-{file_path}"),
                &name,
                file_path,
                &patch,
                turn_id,
                timestamp,
            )]
        }
        "edit" | "edit_file" | "strreplace" | "str_replace" | "str_replace_editor" | "replace"
        | "replace_in_file" | "replace_file_content" => {
            if let Some(edits) = input
                .get("Edits")
                .or_else(|| input.get("edits"))
                .and_then(|v| v.as_array())
                && !edits.is_empty()
            {
                let mut diffs = Vec::new();
                for (idx, edit) in edits.iter().enumerate() {
                    if let (Some(old_text), Some(new_text)) = (
                        first_raw_str(
                            edit,
                            &["Target", "old_string", "oldString", "old_str", "TargetContent"],
                        ),
                        first_raw_str(
                            edit,
                            &[
                                "Replacement",
                                "new_string",
                                "newString",
                                "new_str",
                                "ReplacementContent",
                            ],
                        ),
                    ) && let Some(patch) = unified_diff(file_path, old_text, new_text, 3)
                    {
                        diffs.push(make_diff(
                            format!("{id_prefix}-{idx}-{file_path}"),
                            &name,
                            file_path,
                            &patch,
                            turn_id,
                            timestamp,
                        ));
                    }
                }
                return diffs;
            }
            let (Some(old_text), Some(new_text)) = (
                first_raw_str(
                    &input,
                    &[
                        "old_string",
                        "oldString",
                        "old_str",
                        "search",
                        "Target",
                        "TargetContent",
                    ],
                ),
                first_raw_str(
                    &input,
                    &[
                        "new_string",
                        "newString",
                        "new_str",
                        "replace",
                        "Replacement",
                        "ReplacementContent",
                    ],
                ),
            ) else {
                return Vec::new();
            };
            let Some(patch) = unified_diff(file_path, old_text, new_text, 3) else {
                return Vec::new();
            };
            vec![make_diff(
                format!("{id_prefix}-{file_path}"),
                &name,
                file_path,
                &patch,
                turn_id,
                timestamp,
            )]
        }
        _ => Vec::new(),
    }
}

// MARK: - Pure-Rust Myers Unified Diff

pub fn unified_diff(
    path: &str,
    old_text: &str,
    new_text: &str,
    context_lines: usize,
) -> Option<String> {
    if old_text == new_text {
        return None;
    }
    let old_lines = split_lines(old_text);
    let new_lines = split_lines(new_text);
    if old_lines == new_lines {
        return None;
    }
    if old_lines.is_empty() {
        return Some(added_file_patch_lines(path, &new_lines));
    }
    if new_lines.is_empty() {
        return Some(deleted_file_patch_lines(path, &old_lines));
    }

    let min_count = old_lines.len().min(new_lines.len());
    let mut prefix_count = 0usize;
    while prefix_count < min_count && old_lines[prefix_count] == new_lines[prefix_count] {
        prefix_count += 1;
    }
    let mut suffix_count = 0usize;
    while suffix_count < min_count - prefix_count
        && old_lines[old_lines.len() - 1 - suffix_count]
            == new_lines[new_lines.len() - 1 - suffix_count]
    {
        suffix_count += 1;
    }

    let old_mid = &old_lines[prefix_count..(old_lines.len() - suffix_count)];
    let new_mid = &new_lines[prefix_count..(new_lines.len() - suffix_count)];

    enum DiffOp<'a> {
        Equal(usize, usize, &'a str),
        Delete(usize, &'a str),
        Insert(usize, &'a str),
    }
    impl DiffOp<'_> {
        fn is_change(&self) -> bool {
            !matches!(self, Self::Equal(..))
        }
    }

    let mut ops: Vec<DiffOp<'_>> = Vec::new();
    let leading_ctx = prefix_count.min(context_lines);
    let prefix_start = prefix_count - leading_ctx;
    for offset in 0..leading_ctx {
        let idx = prefix_start + offset;
        ops.push(DiffOp::Equal(idx + 1, idx + 1, &old_lines[idx]));
    }

    if old_mid.len() + new_mid.len() <= MAX_MYERS_LINES {
        for op in myers_diff_mid(old_mid, new_mid, prefix_count) {
            ops.push(match op {
                MidOp::Equal(o, n) => DiffOp::Equal(o, n, &old_lines[o - 1]),
                MidOp::Delete(o) => DiffOp::Delete(o, &old_lines[o - 1]),
                MidOp::Insert(n) => DiffOp::Insert(n, &new_lines[n - 1]),
            });
        }
    } else {
        for (i, line) in old_mid.iter().enumerate() {
            ops.push(DiffOp::Delete(prefix_count + i + 1, line));
        }
        for (i, line) in new_mid.iter().enumerate() {
            ops.push(DiffOp::Insert(prefix_count + i + 1, line));
        }
    }

    let trailing_ctx = suffix_count.min(context_lines);
    let old_suffix_start = old_lines.len() - suffix_count;
    let new_suffix_start = new_lines.len() - suffix_count;
    for offset in 0..trailing_ctx {
        ops.push(DiffOp::Equal(
            old_suffix_start + offset + 1,
            new_suffix_start + offset + 1,
            &old_lines[old_suffix_start + offset],
        ));
    }

    let change_indices: Vec<usize> = ops
        .iter()
        .enumerate()
        .filter_map(|(i, op)| op.is_change().then_some(i))
        .collect();
    if change_indices.is_empty() {
        return None;
    }

    let mut hunk_ranges: Vec<(usize, usize)> = Vec::new();
    let mut range_start = change_indices[0].saturating_sub(context_lines);
    let mut range_end = (change_indices[0] + context_lines).min(ops.len() - 1);
    for &ci in &change_indices[1..] {
        let next_start = ci.saturating_sub(context_lines);
        let next_end = (ci + context_lines).min(ops.len() - 1);
        if next_start <= range_end + 1 {
            range_end = range_end.max(next_end);
        } else {
            hunk_ranges.push((range_start, range_end));
            range_start = next_start;
            range_end = next_end;
        }
    }
    hunk_ranges.push((range_start, range_end));

    let mut output = vec![
        format!("diff --git a/{path} b/{path}"),
        format!("--- a/{path}"),
        format!("+++ b/{path}"),
    ];
    for (rs, re) in hunk_ranges {
        let mut old_start = 0usize;
        let mut new_start = 0usize;
        let mut old_count = 0usize;
        let mut new_count = 0usize;
        let mut body = Vec::new();
        for op in &ops[rs..=re] {
            match *op {
                DiffOp::Equal(ol, nl, text) => {
                    if old_start == 0 {
                        old_start = ol;
                    }
                    if new_start == 0 {
                        new_start = nl;
                    }
                    old_count += 1;
                    new_count += 1;
                    body.push(format!(" {text}"));
                }
                DiffOp::Delete(ol, text) => {
                    if old_start == 0 {
                        old_start = ol;
                    }
                    old_count += 1;
                    body.push(format!("-{text}"));
                }
                DiffOp::Insert(nl, text) => {
                    if new_start == 0 {
                        new_start = nl;
                    }
                    new_count += 1;
                    body.push(format!("+{text}"));
                }
            }
        }
        if old_start == 0 {
            old_start = new_start.max(1);
        }
        if new_start == 0 {
            new_start = old_start.max(1);
        }
        output.push(format!("@@ -{old_start},{old_count} +{new_start},{new_count} @@"));
        output.extend(body);
    }

    Some(output.join("\n"))
}

enum MidOp {
    Equal(usize, usize),
    Delete(usize),
    Insert(usize),
}

fn myers_diff_mid(a: &[String], b: &[String], base_offset: usize) -> Vec<MidOp> {
    let n = a.len();
    let m = b.len();
    let max = n + m;
    if max == 0 {
        return Vec::new();
    }
    let offset = max as isize;
    let mut v = vec![0usize; 2 * max + 1];
    let mut trace: Vec<Vec<usize>> = Vec::new();

    'outer: for d in 0..=max {
        trace.push(v.clone());
        let d_i = d as isize;
        let mut k = -d_i;
        while k <= d_i {
            let idx = (k + offset) as usize;
            let mut x = if k == -d_i || (k != d_i && v[idx - 1] < v[idx + 1]) {
                v[idx + 1]
            } else {
                v[idx - 1] + 1
            };
            let mut y = (x as isize - k) as usize;
            while x < n && y < m && a[x] == b[y] {
                x += 1;
                y += 1;
            }
            v[idx] = x;
            if x >= n && y >= m {
                break 'outer;
            }
            k += 2;
        }
    }

    let mut rev_ops = Vec::new();
    let mut x = n;
    let mut y = m;
    for d in (0..trace.len()).rev() {
        let prev_v = &trace[d];
        let d_i = d as isize;
        let k = x as isize - y as isize;
        let idx = (k + offset) as usize;
        let prev_k = if k == -d_i || (k != d_i && prev_v[idx - 1] < prev_v[idx + 1]) {
            k + 1
        } else {
            k - 1
        };
        let prev_x = prev_v[(prev_k + offset) as usize];
        let prev_y = (prev_x as isize - prev_k) as usize;

        while x > prev_x && y > prev_y {
            x -= 1;
            y -= 1;
            rev_ops.push(MidOp::Equal(base_offset + x + 1, base_offset + y + 1));
        }
        if d > 0 {
            if x == prev_x {
                y -= 1;
                rev_ops.push(MidOp::Insert(base_offset + y + 1));
            } else {
                x -= 1;
                rev_ops.push(MidOp::Delete(base_offset + x + 1));
            }
        }
    }
    rev_ops.reverse();
    rev_ops
}

// MARK: - Helpers

fn split_lines(text: &str) -> Vec<String> {
    if text.is_empty() {
        return Vec::new();
    }
    let normalized = text.replace("\r\n", "\n");
    let body = normalized.strip_suffix('\n').unwrap_or(&normalized);
    if body.is_empty() {
        return Vec::new();
    }
    body.split('\n').map(ToString::to_string).collect()
}

fn wrap_unified_diff(raw_diff: &str, old_path: &str, new_path: &str) -> String {
    let trimmed = raw_diff.trim();
    if trimmed.starts_with("diff --git ") || trimmed.starts_with("--- ") {
        return trimmed.to_string();
    }
    format!("diff --git a/{old_path} b/{new_path}\n--- a/{old_path}\n+++ b/{new_path}\n{trimmed}")
}

fn added_file_patch(path: &str, content: &str) -> String {
    added_file_patch_lines(path, &split_lines(content))
}

fn added_file_patch_lines(path: &str, lines: &[String]) -> String {
    let mut out = vec![
        format!("diff --git a/{path} b/{path}"),
        "--- /dev/null".to_string(),
        format!("+++ b/{path}"),
        format!("@@ -0,0 +1,{} @@", lines.len()),
    ];
    for line in lines {
        out.push(format!("+{line}"));
    }
    out.join("\n")
}

fn deleted_file_patch(path: &str, content: &str) -> String {
    deleted_file_patch_lines(path, &split_lines(content))
}

fn deleted_file_patch_lines(path: &str, lines: &[String]) -> String {
    let mut out = vec![
        format!("diff --git a/{path} b/{path}"),
        format!("--- a/{path}"),
        "+++ /dev/null".to_string(),
        format!("@@ -1,{} +0,0 @@", lines.len()),
    ];
    for line in lines {
        out.push(format!("-{line}"));
    }
    out.join("\n")
}

fn make_diff(
    id: String,
    tool_name: &str,
    file_path: &str,
    patch: &str,
    turn_id: Option<&str>,
    timestamp: Option<f64>,
) -> CodeDiffRecord {
    let clipped = clip_patch(patch);
    let (additions, deletions) = count_patch_stats(&clipped);
    CodeDiffRecord {
        id,
        tool_name: tool_name.to_string(),
        file_path: file_path.to_string(),
        patch: clipped,
        additions,
        deletions,
        turn_id: turn_id.map(ToString::to_string),
        timestamp_secs: timestamp,
    }
}

fn clip_patch(patch: &str) -> String {
    if patch.len() <= MAX_PATCH_BYTES {
        return patch.to_string();
    }
    let mut kept = Vec::new();
    let mut total = 0usize;
    for line in patch.split('\n') {
        let added = line.len() + usize::from(!kept.is_empty());
        if total + added > MAX_PATCH_BYTES {
            break;
        }
        kept.push(line);
        total += added;
    }
    kept.join("\n")
}

fn count_patch_stats(patch: &str) -> (usize, usize) {
    let mut additions = 0usize;
    let mut deletions = 0usize;
    let mut in_hunk = false;
    for line in patch.split('\n') {
        if line.starts_with("@@") {
            in_hunk = true;
            continue;
        }
        if line.starts_with("diff --git ")
            || line.starts_with("--- ")
            || line.starts_with("+++ ")
        {
            in_hunk = false;
            continue;
        }
        if !in_hunk {
            continue;
        }
        if line.starts_with('+') {
            additions += 1;
        } else if line.starts_with('-') {
            deletions += 1;
        }
    }
    (additions, deletions)
}

fn dictionary_input(raw: Option<&serde_json::Value>) -> Option<serde_json::Value> {
    let raw = raw?;
    if raw.is_object() {
        return Some(raw.clone());
    }
    if let Some(s) = raw.as_str()
        && let Ok(parsed) = serde_json::from_str::<serde_json::Value>(s)
        && parsed.is_object()
    {
        return Some(parsed);
    }
    None
}

fn extract_patch_text(raw: Option<&serde_json::Value>) -> Option<String> {
    let raw = raw?;
    if let Some(s) = raw.as_str() {
        if let Ok(parsed) = serde_json::from_str::<serde_json::Value>(s)
            && parsed.is_object()
        {
            return first_raw_str(&parsed, &["patch", "input", "content", "diff"])
                .map(ToString::to_string);
        }
        return Some(s.to_string());
    }
    if raw.is_object() {
        return first_raw_str(raw, &["patch", "input", "content", "diff"]).map(ToString::to_string);
    }
    None
}

fn first_raw_str<'a>(obj: &'a serde_json::Value, keys: &[&str]) -> Option<&'a str> {
    for &key in keys {
        if let Some(s) = obj.get(key).and_then(|v| v.as_str()) {
            return Some(s);
        }
    }
    None
}

fn diff_output_indicates_failure(raw: Option<&serde_json::Value>) -> bool {
    let Some(raw) = raw else {
        return false;
    };
    if let Some(obj) = raw.as_object() {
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
        if let Some(err) = obj.get("error").and_then(|v| v.as_str())
            && !err.trim().is_empty()
        {
            return true;
        }
        return false;
    }
    if let Some(text) = raw.as_str() {
        if text.contains("apply_patch verification failed") {
            return true;
        }
        if let Some(idx) = text.find("Exit code:") {
            let after = text[idx + "Exit code:".len()..].trim_start();
            let digits: String = after
                .chars()
                .take_while(|c| c.is_ascii_digit() || *c == '-')
                .collect();
            if let Ok(code) = digits.parse::<i64>()
                && code != 0
            {
                return true;
            }
        }
    }
    false
}

fn for_each_json_line<F>(path: &Path, markers: &[&str], mut body: F)
where
    F: FnMut(&serde_json::Value),
{
    let Ok(file) = File::open(path) else {
        return;
    };
    let reader = BufReader::new(file);
    for line in reader.lines().map_while(Result::ok) {
        let trimmed = line.trim_end_matches('\r');
        if trimmed.is_empty() {
            continue;
        }
        if !markers.is_empty() && !markers.iter().any(|m| trimmed.contains(m)) {
            continue;
        }
        if let Ok(json) = serde_json::from_str::<serde_json::Value>(trimmed) {
            body(&json);
        }
    }
}

// MARK: - Contribution Hook Turn-Snapshot Diffs

const MAX_SNAPSHOT_BLOB_BYTES: usize = 2 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
struct SnapshotFileState {
    exists: bool,
    blob_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct SnapshotChangeKey {
    scope_id: String,
    root_id: String,
    path: String,
}

#[derive(Debug, Clone)]
struct SnapshotChange {
    key: SnapshotChangeKey,
    id: String,
    tool_name: String,
    file_path: String,
    before: SnapshotFileState,
    after: SnapshotFileState,
    turn_id: Option<String>,
    timestamp_secs: Option<f64>,
}

/// Loads and merges Trae AI contribution turn-snapshot diffs for `session_id`
/// using pure-Rust Myers unified diffs (no external `git` subprocess spawns).
pub fn load_contribution_diffs(
    session_id: &str,
    log_directory: Option<&Path>,
) -> Vec<CodeDiffRecord> {
    let trimmed_id = session_id.trim();
    if trimmed_id.is_empty()
        || trimmed_id.contains('/')
        || trimmed_id.contains('\\')
        || trimmed_id.contains("..")
    {
        return Vec::new();
    }

    let roots: Vec<PathBuf> = if let Some(dir) = log_directory {
        vec![dir.to_path_buf()]
    } else {
        default_contribution_log_directories()
    };

    for root in roots {
        let diffs = load_contribution_diffs_from_root(trimmed_id, &root);
        if !diffs.is_empty() {
            return diffs;
        }
    }
    Vec::new()
}

fn default_contribution_log_directories() -> Vec<PathBuf> {
    let home = std::env::var("HOME").ok().map(PathBuf::from);
    if let Ok(override_raw) = std::env::var("AI_CONTRIBUTION_LOG_DIR") {
        let trimmed = override_raw.trim();
        if !trimmed.is_empty() {
            let expanded = if trimmed == "~" {
                home.clone().unwrap_or_else(|| PathBuf::from(trimmed))
            } else if let Some(rest) = trimmed.strip_prefix("~/") {
                home.as_ref()
                    .map(|h| h.join(rest))
                    .unwrap_or_else(|| PathBuf::from(trimmed))
            } else {
                PathBuf::from(trimmed)
            };
            return vec![expanded];
        }
    }
    let Some(home) = home else {
        return Vec::new();
    };
    vec![
        home.join(".trae/hooks/ai-contribution-v2"),
        home.join(".trae/hooks/ai-contribution-sdk"),
    ]
}

fn load_contribution_diffs_from_root(session_id: &str, root: &Path) -> Vec<CodeDiffRecord> {
    let states_dir = root.join("turn-snapshots");
    let blobs_dir = root.join("snapshot-blobs");
    let Ok(entries) = fs::read_dir(&states_dir) else {
        return Vec::new();
    };

    let prefix = format!("{session_id}-");
    let mut state_files: Vec<(String, PathBuf)> = entries
        .flatten()
        .filter_map(|entry| {
            let path = entry.path();
            let name = path.file_name()?.to_str()?.to_string();
            if name.starts_with(&prefix) && name.ends_with(".json") {
                Some((name, path))
            } else {
                None
            }
        })
        .collect();
    state_files.sort_by(|a, b| a.0.cmp(&b.0));

    let mut changes: Vec<SnapshotChange> = Vec::new();
    for (file_name, state_path) in state_files {
        let Ok(raw) = fs::read(&state_path) else {
            continue;
        };
        let Ok(state) = serde_json::from_slice::<serde_json::Value>(&raw) else {
            continue;
        };
        let Some(spans) = state.get("toolSpans").and_then(|v| v.as_object()) else {
            continue;
        };
        let turn_id = state
            .get("turnId")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(ToString::to_string);
        let scope_id = turn_id.clone().unwrap_or_else(|| file_name.clone());

        let mut sorted_spans: Vec<(&String, &serde_json::Value)> = spans.iter().collect();
        sorted_spans.sort_by(|a, b| a.0.cmp(b.0));

        for (tool_id, raw_span) in sorted_spans {
            let Some(span) = raw_span.as_object() else {
                continue;
            };
            let Some(roots_obj) = span.get("roots").and_then(|v| v.as_object()) else {
                continue;
            };
            let tool_name = span
                .get("toolName")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("Tool")
                .to_string();
            let timestamp_secs = parse_timestamp_secs(span.get("startedAt"));

            let mut sorted_roots: Vec<(&String, &serde_json::Value)> = roots_obj.iter().collect();
            sorted_roots.sort_by(|a, b| a.0.cmp(b.0));

            for (root_id, raw_root) in sorted_roots {
                let Some(root_state) = raw_root.as_object() else {
                    continue;
                };
                let Some(before_files) = root_state
                    .get("before")
                    .and_then(|v| v.get("files"))
                    .and_then(|v| v.as_object())
                else {
                    continue;
                };
                let Some(after_files) = root_state
                    .get("after")
                    .and_then(|v| v.get("files"))
                    .and_then(|v| v.as_object())
                else {
                    continue;
                };

                let mut paths: Vec<&String> = before_files
                    .keys()
                    .chain(after_files.keys())
                    .collect::<HashSet<_>>()
                    .into_iter()
                    .collect();
                paths.sort();

                for path in paths {
                    let old_state = parse_snapshot_file_state(before_files.get(path));
                    let new_state = parse_snapshot_file_state(after_files.get(path));
                    if old_state == new_state {
                        continue;
                    }
                    changes.push(SnapshotChange {
                        key: SnapshotChangeKey {
                            scope_id: scope_id.clone(),
                            root_id: root_id.clone(),
                            path: path.clone(),
                        },
                        id: format!("{file_name}-{tool_id}-{path}"),
                        tool_name: tool_name.clone(),
                        file_path: path.clone(),
                        before: old_state,
                        after: new_state,
                        turn_id: turn_id.clone(),
                        timestamp_secs,
                    });
                }
            }
        }
    }

    changes.sort_by(|lhs, rhs| {
        lhs.timestamp_secs
            .unwrap_or(f64::NEG_INFINITY)
            .total_cmp(&rhs.timestamp_secs.unwrap_or(f64::NEG_INFINITY))
            .then_with(|| lhs.id.cmp(&rhs.id))
    });

    let mut merged: HashMap<SnapshotChangeKey, SnapshotChange> = HashMap::new();
    for change in changes {
        if let Some(existing) = merged.get_mut(&change.key) {
            existing.after = change.after;
            if existing.timestamp_secs.is_none() {
                existing.timestamp_secs = change.timestamp_secs;
            }
        } else {
            merged.insert(change.key.clone(), change);
        }
    }

    let mut diffs: Vec<CodeDiffRecord> = merged
        .into_values()
        .filter_map(|change| {
            if change.before == change.after {
                return None;
            }
            let patch = build_snapshot_patch(
                &change.file_path,
                &change.before,
                &change.after,
                &blobs_dir,
            )?;
            Some(make_diff(
                change.id,
                &change.tool_name,
                &change.file_path,
                &patch,
                change.turn_id.as_deref(),
                change.timestamp_secs,
            ))
        })
        .collect();

    diffs.sort_by(|lhs, rhs| {
        lhs.timestamp_secs
            .unwrap_or(f64::NEG_INFINITY)
            .total_cmp(&rhs.timestamp_secs.unwrap_or(f64::NEG_INFINITY))
            .then_with(|| lhs.id.cmp(&rhs.id))
    });
    diffs
}

fn parse_snapshot_file_state(raw: Option<&serde_json::Value>) -> SnapshotFileState {
    let Some(obj) = raw.and_then(|v| v.as_object()) else {
        return SnapshotFileState {
            exists: false,
            blob_id: None,
        };
    };
    SnapshotFileState {
        exists: obj.get("exists").and_then(|v| v.as_bool()).unwrap_or(false),
        blob_id: obj
            .get("blobId")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(ToString::to_string),
    }
}

fn read_snapshot_blob_text(blobs_dir: &Path, blob_id: &str) -> Option<String> {
    if blob_id.contains('/') || blob_id.contains('\\') || blob_id.contains("..") {
        return None;
    }
    let path = blobs_dir.join(blob_id);
    let file = File::open(path).ok()?;
    let mut buf = Vec::new();
    file.take(MAX_SNAPSHOT_BLOB_BYTES as u64 + 1)
        .read_to_end(&mut buf)
        .ok()?;
    if buf.len() > MAX_SNAPSHOT_BLOB_BYTES || buf.contains(&0) {
        return None;
    }
    Some(String::from_utf8_lossy(&buf).into_owned())
}

fn build_snapshot_patch(
    file_path: &str,
    before: &SnapshotFileState,
    after: &SnapshotFileState,
    blobs_dir: &Path,
) -> Option<String> {
    let old_text = if before.exists {
        let id = before.blob_id.as_deref()?;
        read_snapshot_blob_text(blobs_dir, id)?
    } else {
        String::new()
    };
    let new_text = if after.exists {
        let id = after.blob_id.as_deref()?;
        read_snapshot_blob_text(blobs_dir, id)?
    } else {
        String::new()
    };
    if old_text == new_text {
        return None;
    }
    if !before.exists && after.exists {
        return Some(added_file_patch(file_path, &new_text));
    }
    if before.exists && !after.exists {
        return Some(deleted_file_patch(file_path, &old_text));
    }
    unified_diff(file_path, &old_text, &new_text, 3)
}

#[cfg(test)]
mod contribution_tests {
    use super::*;

    #[test]
    fn merges_repeated_contribution_snapshots_for_same_file_within_turn() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-contrib-diff-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp);
        let states = tmp.join("turn-snapshots");
        let blobs = tmp.join("snapshot-blobs");
        fs::create_dir_all(&states).unwrap();
        fs::create_dir_all(&blobs).unwrap();

        fs::write(blobs.join("b1"), "let value = 1\n").unwrap();
        fs::write(blobs.join("b2"), "let value = 2\n").unwrap();
        fs::write(blobs.join("b3"), "let value = 3\nlet added = true\n").unwrap();

        let state = serde_json::json!({
            "turnId": "turn-1",
            "toolSpans": {
                "tool-2": {
                    "toolName": "Edit",
                    "startedAt": "2026-07-29T10:00:02.000Z",
                    "roots": {
                        "r1": {
                            "before": { "files": { "Sources/File.swift": { "exists": true, "blobId": "b2" } } },
                            "after": { "files": { "Sources/File.swift": { "exists": true, "blobId": "b3" } } }
                        }
                    }
                },
                "tool-1": {
                    "toolName": "Edit",
                    "startedAt": "2026-07-29T10:00:01.000Z",
                    "roots": {
                        "r1": {
                            "before": { "files": { "Sources/File.swift": { "exists": true, "blobId": "b1" } } },
                            "after": { "files": { "Sources/File.swift": { "exists": true, "blobId": "b2" } } }
                        }
                    }
                }
            }
        });
        fs::write(
            states.join("session-1-turn-1.json"),
            serde_json::to_vec(&state).unwrap(),
        )
        .unwrap();

        let diffs = load_contribution_diffs("session-1", Some(&tmp));
        assert_eq!(diffs.len(), 1);
        assert_eq!(diffs[0].file_path, "Sources/File.swift");
        assert!(diffs[0].patch.contains("-let value = 1"));
        assert!(diffs[0].patch.contains("+let value = 3"));
        assert!(diffs[0].patch.contains("+let added = true"));
        assert!(!diffs[0].patch.contains("let value = 2"));
        assert_eq!(diffs[0].additions, 2);
        assert_eq!(diffs[0].deletions, 1);
        assert_eq!(diffs[0].turn_id.as_deref(), Some("turn-1"));

        let _ = fs::remove_dir_all(&tmp);
    }
}
