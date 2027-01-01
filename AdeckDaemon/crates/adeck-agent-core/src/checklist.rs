//! Canonical cross-Agent task/step checklist reducer.
//!
//! Normalizes structured plan, todo, and step-checklist tool calls across all
//! supported CLI Agents into a single `SessionChecklist` model:
//! - Antigravity (`agy`): `update_steps` (`steps: [{title, status: pending|in_progress|done|skipped|failed}]`)
//! - Claude Code: `TodoWrite` (`todos: [{content, status, activeForm}]`) and
//!   incremental `TaskCreate` / `TaskUpdate` (`subject`, `activeForm`, `taskId`, `deleted`)
//! - OpenAI Codex & TraeCLI: `update_plan` (`plan: [{step, status}]`, `explanation`)
//!   and rollout `event_msg(plan_update)`
//! - Cursor: `updateTodosToolCall` / `todoWriteToolCall` / `todo_write` / `TodoWrite`
//!   (supporting both full replacement and `merge: true` incremental upserts)
//! - Gemini CLI: `write_todos` (`todos: [{description, status: pending|in_progress|completed|cancelled|blocked}]`)
//! - OpenCode: `todowrite` (`todos: [{id, content, status, priority}]`) plus SQLite `todo` table fallback
//! - Tier-1 / generic agents: `manage_todo_list`, `update_todo_list`, `set_plan`, `create_task`, `update_task`, etc.

use std::path::Path;

use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::tools::ToolUseRecord;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ChecklistStepStatus {
    Pending,
    InProgress,
    Completed,
    Failed,
    Skipped,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ChecklistStep {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_form: Option<String>,
    pub status: ChecklistStepStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub priority: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct SessionChecklist {
    pub steps: Vec<ChecklistStep>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub explanation: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_tool: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_secs: Option<f64>,
}

/// Compact structured metadata for rendering an individual checklist tool call
/// cleanly inside a conversation tool group without upper layers parsing raw JSON.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ChecklistToolMeta {
    /// `"replace" | "merge" | "create" | "update"`
    pub kind: String,
    pub completed: usize,
    pub total: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<ChecklistStepStatus>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ChecklistToolOp {
    ReplaceOrMerge,
    ReadSnapshot,
    Clear,
    Create,
    Update,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ParsedStatus {
    Status(ChecklistStepStatus),
    Deleted,
}

/// Strips namespace prefixes (`default_api:`, `functions.`, `tools.`) and lowercases.
fn strip_tool_namespace(raw_name: &str) -> String {
    let trimmed = raw_name.trim();
    let without_ns = trimmed
        .rsplit_once(':')
        .map(|(_, tail)| tail)
        .unwrap_or(trimmed);
    let without_dot = without_ns
        .rsplit_once('.')
        .map(|(_, tail)| tail)
        .unwrap_or(without_ns);
    without_dot
        .chars()
        .filter(|c| *c != '_' && *c != '-' && !c.is_whitespace())
        .flat_map(char::to_lowercase)
        .collect()
}

fn classify_tool_op(raw_name: &str) -> Option<ChecklistToolOp> {
    match strip_tool_namespace(raw_name).as_str() {
        // Guard explicitly against Claude/Zed plan-approval prompts (not checklists).
        "exitplanmode" | "exitspecmode" => None,
        "updatesteps"
        | "todowrite"
        | "writetodos"
        | "updatetodos"
        | "updatetodostoolcall"
        | "todowritetoolcall"
        | "todolist"
        | "updateplan"
        | "planupdate"
        | "setplan"
        | "writeplan"
        | "managetodolist"
        | "updatetodolist"
        | "settodos"
        | "tasklistupdate" => Some(ChecklistToolOp::ReplaceOrMerge),
        "todoread" | "readtodos" => Some(ChecklistToolOp::ReadSnapshot),
        "planremoved" | "clearplan" | "cleartodos" => Some(ChecklistToolOp::Clear),
        "taskcreate" | "createtask" | "addtodo" | "todoadd" | "addtask" => {
            Some(ChecklistToolOp::Create)
        }
        "taskupdate" | "updatetask" | "updatetodo" | "completetask" => {
            Some(ChecklistToolOp::Update)
        }
        _ => None,
    }
}

/// Returns `true` when `raw_name` corresponds to any supported Agent checklist,
/// plan, or todo tool.
pub fn is_checklist_tool_name(raw_name: &str) -> bool {
    classify_tool_op(raw_name).is_some()
}

/// Unwraps `callDynamicTool` envelopes (`toolName`/`arguments`) and parses JSON input.
fn unwrap_tool_name_and_args(raw_name: &str, raw_input: &str) -> (String, Option<Value>) {
    let parsed_input = parse_json_value(raw_input);
    if strip_tool_namespace(raw_name) == "calldynamictool"
        && let Some(obj) = parsed_input.as_ref().and_then(Value::as_object)
        && let Some(dyn_name) = first_non_empty_str(obj, &["toolName", "tool_name", "name"])
    {
        let nested = obj
            .get("arguments")
            .or_else(|| obj.get("input"))
            .and_then(|v| match v {
                Value::String(s) => parse_json_value(s),
                other => Some(other.clone()),
            })
            .or(parsed_input);
        return (dyn_name, nested);
    }
    (raw_name.trim().to_string(), parsed_input)
}

fn parse_json_value(raw: &str) -> Option<Value> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.starts_with('{') || trimmed.starts_with('[') {
        serde_json::from_str::<Value>(trimmed).ok()
    } else {
        None
    }
}

fn first_non_empty_str(
    obj: &serde_json::Map<String, Value>,
    keys: &[&str],
) -> Option<String> {
    for key in keys {
        if let Some(val) = obj.get(*key) {
            match val {
                Value::String(s) => {
                    let trimmed = s.trim();
                    if !trimmed.is_empty() {
                        return Some(trimmed.to_string());
                    }
                }
                Value::Number(n) => return Some(n.to_string()),
                _ => {}
            }
        }
    }
    None
}

fn parse_status_str(raw: &str) -> ParsedStatus {
    let normalized: String = raw
        .trim()
        .chars()
        .filter(|c| *c != '_' && *c != '-' && !c.is_whitespace())
        .flat_map(char::to_lowercase)
        .collect();
    // Strip protobuf/enum prefixes used by Cursor (`TODO_STATUS_COMPLETED`),
    // ACP, and typed SDKs (`STEP_STATUS_IN_PROGRESS`, `TASK_STATUS_DONE`).
    let stripped = normalized
        .strip_prefix("todostatus")
        .or_else(|| normalized.strip_prefix("stepstatus"))
        .or_else(|| normalized.strip_prefix("taskstatus"))
        .or_else(|| normalized.strip_prefix("planstatus"))
        .unwrap_or(normalized.as_str());
    match stripped {
        "deleted" | "removed" | "delete" | "remove" => ParsedStatus::Deleted,
        "completed" | "done" | "finished" | "complete" | "passed" | "succeeded" | "checked"
        | "x" => ParsedStatus::Status(ChecklistStepStatus::Completed),
        "inprogress" | "running" | "active" | "working" | "doing" | "started" => {
            ParsedStatus::Status(ChecklistStepStatus::InProgress)
        }
        "failed" | "error" | "errored" | "blocked" => {
            ParsedStatus::Status(ChecklistStepStatus::Failed)
        }
        "skipped" | "cancelled" | "canceled" | "dropped" | "dismissed" | "wontfix" => {
            ParsedStatus::Status(ChecklistStepStatus::Skipped)
        }
        _ => ParsedStatus::Status(ChecklistStepStatus::Pending),
    }
}

fn parse_step_status_from_obj(obj: &serde_json::Map<String, Value>) -> Option<ParsedStatus> {
    if let Some(raw) = first_non_empty_str(obj, &["status", "state"]) {
        return Some(parse_status_str(&raw));
    }
    if let Some(done) = obj
        .get("completed")
        .or_else(|| obj.get("done"))
        .and_then(Value::as_bool)
    {
        return Some(ParsedStatus::Status(if done {
            ChecklistStepStatus::Completed
        } else {
            ChecklistStepStatus::Pending
        }));
    }
    None
}

fn extract_step_from_value(val: &Value) -> Option<(Option<ChecklistStep>, bool, Option<String>)> {
    let obj = val.as_object()?;
    let id = first_non_empty_str(obj, &["id", "taskId", "task_id"]);
    let status = parse_step_status_from_obj(obj)
        .unwrap_or(ParsedStatus::Status(ChecklistStepStatus::Pending));
    if status == ParsedStatus::Deleted {
        return Some((None, true, id));
    }
    let ParsedStatus::Status(step_status) = status else {
        return None;
    };
    let title = first_non_empty_str(
        obj,
        &[
            "title",
            "subject",
            "content",
            "step",
            "description",
            "text",
            "label",
            "name",
        ],
    )?;
    let active_form = first_non_empty_str(
        obj,
        &["activeForm", "active_form", "activeLabel", "active_label"],
    )
    .filter(|af| af != &title);
    let priority = first_non_empty_str(obj, &["priority"]).map(|p| p.to_ascii_lowercase());
    Some((
        Some(ChecklistStep {
            id: id.clone(),
            title,
            active_form,
            status: step_status,
            priority,
        }),
        false,
        id,
    ))
}

fn extract_items_array(args: &Value) -> Option<Vec<Value>> {
    if let Some(arr) = args.as_array() {
        return Some(arr.clone());
    }
    let obj = args.as_object()?;
    for key in [
        "steps",
        "todos",
        "newTodos",
        "new_todos",
        "plan",
        "tasks",
        "items",
        "entries",
    ] {
        if let Some(val) = obj.get(key) {
            if let Some(arr) = val.as_array() {
                return Some(arr.clone());
            }
            if let Some(s) = val.as_str()
                && let Ok(Value::Array(arr)) = serde_json::from_str::<Value>(s.trim())
            {
                return Some(arr);
            }
            // ACP / Antigravity named plan envelope: `{ "plan": { "type": "items", "entries": [...] } }`
            if let Some(nested) = val.as_object() {
                for nested_key in ["entries", "steps", "items", "todos"] {
                    if let Some(arr) = nested.get(nested_key).and_then(Value::as_array) {
                        return Some(arr.clone());
                    }
                }
            }
        }
    }
    None
}

/// Checks whether an `update_steps` / checklist tool's raw `args` contains a valid
/// parseable step array (used to detect truncated `transcript.jsonl` lines).
pub fn args_have_parseable_checklist_items(args: Option<&Value>) -> bool {
    let Some(args) = args else {
        return false;
    };
    extract_items_array(args).is_some()
}

fn extract_created_task_id(output: Option<&str>) -> Option<String> {
    let text = output?.trim();
    if text.is_empty() {
        return None;
    }
    // 1. JSON output object (`{"taskId":"2"}` or `{"id":"2"}` or `{"task":{"id":"2"}}`).
    if let Some(val) = parse_json_value(text)
        && let Some(obj) = val.as_object()
    {
        if let Some(id) = first_non_empty_str(obj, &["taskId", "task_id", "id"]) {
            return Some(id);
        }
        if let Some(nested) = obj.get("task").and_then(Value::as_object)
            && let Some(id) = first_non_empty_str(nested, &["taskId", "task_id", "id"])
        {
            return Some(id);
        }
    }
    // 2. Human-readable Claude Code TaskCreate output: e.g. "Task #2 created successfully: ..."
    let lower = text.to_ascii_lowercase();
    if let Some(pos) = lower.find("task #") {
        let rest = &text[pos + 6..];
        let digits: String = rest.chars().take_while(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_').collect();
        if !digits.is_empty() {
            return Some(digits);
        }
    }
    None
}

/// Computes compact structured metadata for a single checklist tool call so UI
/// tool-step rows can show localized progress instead of raw JSON.
pub fn summarize_checklist_tool(name: &str, input: &str) -> Option<ChecklistToolMeta> {
    let (unwrapped_name, args_opt) = unwrap_tool_name_and_args(name, input);
    let op = classify_tool_op(&unwrapped_name)?;
    let args = args_opt?;

    match op {
        ChecklistToolOp::ReplaceOrMerge => {
            let merge = args
                .as_object()
                .and_then(|o| o.get("merge"))
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let raw_items = extract_items_array(&args)?;
            let mut steps = Vec::with_capacity(raw_items.len());
            for item in &raw_items {
                if let Some((Some(step), false, _)) = extract_step_from_value(item) {
                    steps.push(step);
                }
            }
            let completed = steps
                .iter()
                .filter(|s| s.status == ChecklistStepStatus::Completed)
                .count();
            let active_title = steps
                .iter()
                .find(|s| s.status == ChecklistStepStatus::InProgress)
                .map(|s| s.active_form.clone().unwrap_or_else(|| s.title.clone()))
                .or_else(|| {
                    args.as_object()
                        .and_then(|o| first_non_empty_str(o, &["explanation", "summary"]))
                })
                .or_else(|| steps.first().map(|s| s.title.clone()));
            Some(ChecklistToolMeta {
                kind: if merge { "merge" } else { "replace" }.to_string(),
                completed,
                total: steps.len(),
                active_title,
                task_id: None,
                status: None,
            })
        }
        ChecklistToolOp::ReadSnapshot => Some(ChecklistToolMeta {
            kind: "replace".to_string(),
            completed: 0,
            total: 0,
            active_title: None,
            task_id: None,
            status: None,
        }),
        ChecklistToolOp::Clear => Some(ChecklistToolMeta {
            kind: "replace".to_string(),
            completed: 0,
            total: 0,
            active_title: None,
            task_id: None,
            status: None,
        }),
        ChecklistToolOp::Create => {
            let obj = args.as_object()?;
            let title = first_non_empty_str(
                obj,
                &["subject", "title", "content", "step", "description", "text"],
            );
            let task_id = first_non_empty_str(obj, &["id", "taskId", "task_id"]);
            Some(ChecklistToolMeta {
                kind: "create".to_string(),
                completed: 0,
                total: 1,
                active_title: title,
                task_id,
                status: Some(ChecklistStepStatus::Pending),
            })
        }
        ChecklistToolOp::Update => {
            let obj = args.as_object()?;
            let task_id = first_non_empty_str(obj, &["taskId", "task_id", "id"]);
            let title = first_non_empty_str(
                obj,
                &[
                    "activeForm",
                    "active_form",
                    "subject",
                    "title",
                    "content",
                    "description",
                ],
            );
            let parsed_status = parse_step_status_from_obj(obj);
            let status = match parsed_status {
                Some(ParsedStatus::Status(st)) => Some(st),
                Some(ParsedStatus::Deleted) => Some(ChecklistStepStatus::Skipped),
                None => None,
            };
            Some(ChecklistToolMeta {
                kind: "update".to_string(),
                completed: usize::from(status == Some(ChecklistStepStatus::Completed)),
                total: 1,
                active_title: title,
                task_id,
                status,
            })
        }
    }
}

/// Reduces an ordered list of parsed `ToolUseRecord`s into the session's latest
/// canonical `SessionChecklist`.
fn checklist_is_finished(steps: &[ChecklistStep]) -> bool {
    !steps.is_empty()
        && !steps.iter().any(|s| {
            matches!(
                s.status,
                ChecklistStepStatus::Pending | ChecklistStepStatus::InProgress
            )
        })
}

fn checklists_share_steps(existing: &[ChecklistStep], incoming: &[ChecklistStep]) -> bool {
    if existing.is_empty() || incoming.is_empty() {
        return false;
    }
    incoming.iter().any(|inc| {
        let inc_title = inc.title.trim();
        existing.iter().any(|cur| {
            if let (Some(a), Some(b)) = (cur.id.as_deref(), inc.id.as_deref())
                && !a.is_empty()
                && a == b
            {
                return true;
            }
            !inc_title.is_empty() && cur.title.trim().eq_ignore_ascii_case(inc_title)
        })
    })
}

fn push_checklist_dedup(out: &mut Vec<SessionChecklist>, cl: SessionChecklist) {
    if cl.steps.is_empty() {
        return;
    }
    if let Some(ref tid) = cl.turn_id
        && let Some(pos) = out.iter().position(|c| c.turn_id.as_deref() == Some(tid.as_str()))
    {
        out[pos] = cl;
        return;
    }
    out.push(cl);
}

/// Reduces an ordered list of session `ToolUseRecord`s into the chronological
/// list of per-turn `SessionChecklist` snapshots so completed task checklists
/// stay preserved inline on their owning turns even when later turns create
/// replacement checklists.
pub fn reduce_checklists_from_tools(tools: &[ToolUseRecord]) -> Vec<SessionChecklist> {
    let mut archived: Vec<SessionChecklist> = Vec::new();
    let mut steps: Vec<ChecklistStep> = Vec::new();
    let mut explanation: Option<String> = None;
    let mut source_tool: Option<String> = None;
    let mut turn_id: Option<String> = None;
    let mut updated_at_secs: Option<f64> = None;
    let mut next_auto_id: u64 = 1;
    let mut saw_any = false;

    for tool in tools {
        let tool_status = tool.status.trim().to_ascii_lowercase();
        // Peer convention (Orca `native-chat-task-list-state.ts`): failed/rejected
        // checklist tool calls must never overwrite or clear the last valid checklist.
        if tool_status == "failed" || tool_status == "error" {
            continue;
        }
        let is_running = tool_status == "running" || tool_status == "in_progress";

        let (unwrapped_name, args_opt) = unwrap_tool_name_and_args(&tool.name, &tool.input);
        let Some(op) = classify_tool_op(&unwrapped_name) else {
            continue;
        };

        if op == ChecklistToolOp::Clear {
            if !is_running {
                steps.clear();
                explanation = None;
                source_tool = Some(unwrapped_name);
                turn_id = tool.turn_id.clone();
                updated_at_secs = tool.timestamp_secs;
            }
            continue;
        }

        if op == ChecklistToolOp::ReadSnapshot {
            let output_val = tool.output.as_deref().and_then(parse_json_value);
            let Some(raw_items) = output_val.as_ref().and_then(extract_items_array) else {
                continue;
            };
            let mut parsed = Vec::with_capacity(raw_items.len());
            for item in &raw_items {
                if let Some((Some(step), false, _)) = extract_step_from_value(item) {
                    parsed.push(step);
                }
            }
            if !parsed.is_empty() {
                if saw_any
                    && !steps.is_empty()
                    && let (Some(prev_tid), Some(next_tid)) =
                        (turn_id.as_deref(), tool.turn_id.as_deref())
                    && prev_tid != next_tid
                    && (checklist_is_finished(&steps) || !checklists_share_steps(&steps, &parsed))
                {
                    push_checklist_dedup(
                        &mut archived,
                        SessionChecklist {
                            steps: std::mem::take(&mut steps),
                            explanation: explanation.take(),
                            source_tool: source_tool.clone(),
                            turn_id: turn_id.clone(),
                            updated_at_secs,
                        },
                    );
                }
                steps = parsed;
                saw_any = true;
                source_tool = Some(unwrapped_name);
                turn_id = tool.turn_id.clone();
                updated_at_secs = tool.timestamp_secs;
            }
            continue;
        }

        let Some(args) = args_opt else {
            continue;
        };

        match op {
            ChecklistToolOp::ReadSnapshot | ChecklistToolOp::Clear => {}
            ChecklistToolOp::ReplaceOrMerge => {
                let Some(raw_items) = extract_items_array(&args) else {
                    continue;
                };
                // An in-flight empty snapshot must not flicker the dock off before completion.
                if is_running && raw_items.is_empty() {
                    continue;
                }
                let merge = args
                    .as_object()
                    .and_then(|o| o.get("merge"))
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let next_explanation = args
                    .as_object()
                    .and_then(|o| first_non_empty_str(o, &["explanation", "summary", "note"]));

                if merge {
                    for item in &raw_items {
                        let Some((step_opt, is_deleted, item_id)) = extract_step_from_value(item)
                        else {
                            continue;
                        };
                        if is_deleted {
                            if let Some(ref del_id) = item_id {
                                steps.retain(|s| s.id.as_deref() != Some(del_id.as_str()));
                            }
                            continue;
                        }
                        if let Some(step) = step_opt {
                            if let Some(ref sid) = step.id
                                && let Ok(num) = sid.parse::<u64>()
                            {
                                next_auto_id = next_auto_id.max(num.saturating_add(1));
                            }
                            let existing_idx = if let Some(ref sid) = step.id {
                                steps
                                    .iter()
                                    .position(|s| s.id.as_deref() == Some(sid.as_str()))
                            } else {
                                steps.iter().position(|s| s.title == step.title)
                            };
                            if let Some(idx) = existing_idx {
                                steps[idx].status = step.status;
                                if !step.title.is_empty() {
                                    steps[idx].title = step.title;
                                }
                                if step.active_form.is_some() {
                                    steps[idx].active_form = step.active_form;
                                }
                                if step.priority.is_some() {
                                    steps[idx].priority = step.priority;
                                }
                            } else {
                                steps.push(step);
                            }
                        }
                    }
                    if next_explanation.is_some() {
                        explanation = next_explanation;
                    }
                } else {
                    let mut replaced = Vec::with_capacity(raw_items.len());
                    for item in &raw_items {
                        if let Some((Some(step), false, _)) = extract_step_from_value(item) {
                            if let Some(ref sid) = step.id
                                && let Ok(num) = sid.parse::<u64>()
                            {
                                next_auto_id = next_auto_id.max(num.saturating_add(1));
                            }
                            replaced.push(step);
                        }
                    }
                    // If the call supplied non-empty raw items but none were valid steps,
                    // preserve the previous checklist instead of wiping it with malformed data.
                    if !raw_items.is_empty() && replaced.is_empty() {
                        continue;
                    }
                    if saw_any
                        && !steps.is_empty()
                        && !replaced.is_empty()
                        && let (Some(prev_tid), Some(next_tid)) =
                            (turn_id.as_deref(), tool.turn_id.as_deref())
                        && prev_tid != next_tid
                        && (checklist_is_finished(&steps)
                            || !checklists_share_steps(&steps, &replaced))
                    {
                        push_checklist_dedup(
                            &mut archived,
                            SessionChecklist {
                                steps: std::mem::take(&mut steps),
                                explanation: explanation.take(),
                                source_tool: source_tool.clone(),
                                turn_id: turn_id.clone(),
                                updated_at_secs,
                            },
                        );
                    }
                    steps = replaced;
                    explanation = next_explanation;
                }

                saw_any = true;
                source_tool = Some(unwrapped_name);
                turn_id = tool.turn_id.clone();
                updated_at_secs = tool.timestamp_secs;
            }

            ChecklistToolOp::Create => {
                let Some(obj) = args.as_object() else {
                    continue;
                };
                let Some(title) = first_non_empty_str(
                    obj,
                    &[
                        "subject",
                        "title",
                        "content",
                        "step",
                        "description",
                        "text",
                        "label",
                    ],
                ) else {
                    continue;
                };
                // Archive a finished checklist from an earlier turn when a new turn
                // begins creating fresh tasks via incremental `TaskCreate`.
                if saw_any
                    && checklist_is_finished(&steps)
                    && let (Some(prev_tid), Some(next_tid)) =
                        (turn_id.as_deref(), tool.turn_id.as_deref())
                    && prev_tid != next_tid
                {
                    push_checklist_dedup(
                        &mut archived,
                        SessionChecklist {
                            steps: std::mem::take(&mut steps),
                            explanation: explanation.take(),
                            source_tool: source_tool.clone(),
                            turn_id: turn_id.clone(),
                            updated_at_secs,
                        },
                    );
                }
                let explicit_id = first_non_empty_str(obj, &["id", "taskId", "task_id"])
                    .or_else(|| extract_created_task_id(tool.output.as_deref()));
                let assigned_id = if let Some(eid) = explicit_id {
                    if let Ok(num) = eid.parse::<u64>() {
                        next_auto_id = next_auto_id.max(num.saturating_add(1));
                    }
                    eid
                } else {
                    let id = next_auto_id.to_string();
                    next_auto_id = next_auto_id.saturating_add(1);
                    id
                };
                let status = match parse_step_status_from_obj(obj) {
                    Some(ParsedStatus::Status(st)) => st,
                    Some(ParsedStatus::Deleted) => continue,
                    None => ChecklistStepStatus::Pending,
                };
                let active_form = first_non_empty_str(
                    obj,
                    &["activeForm", "active_form", "activeLabel", "active_label"],
                )
                .filter(|af| af != &title);
                let priority = first_non_empty_str(obj, &["priority"])
                    .map(|p| p.to_ascii_lowercase());

                let step = ChecklistStep {
                    id: Some(assigned_id.clone()),
                    title,
                    active_form,
                    status,
                    priority,
                };
                if let Some(idx) = steps
                    .iter()
                    .position(|s| s.id.as_deref() == Some(assigned_id.as_str()))
                {
                    steps[idx] = step;
                } else {
                    steps.push(step);
                }
                saw_any = true;
                source_tool = Some(unwrapped_name);
                turn_id = tool.turn_id.clone();
                updated_at_secs = tool.timestamp_secs;
            }

            ChecklistToolOp::Update => {
                let Some(obj) = args.as_object() else {
                    continue;
                };
                let task_id = first_non_empty_str(obj, &["taskId", "task_id", "id"]);
                let parsed_status = parse_step_status_from_obj(obj);
                let new_title = first_non_empty_str(
                    obj,
                    &["subject", "title", "content", "step", "description", "text"],
                );
                let new_active = first_non_empty_str(
                    obj,
                    &["activeForm", "active_form", "activeLabel", "active_label"],
                );
                let new_priority = first_non_empty_str(obj, &["priority"])
                    .map(|p| p.to_ascii_lowercase());

                let target_idx = if let Some(ref tid) = task_id {
                    steps
                        .iter()
                        .position(|s| s.id.as_deref() == Some(tid.as_str()))
                        .or_else(|| {
                            tid.parse::<usize>()
                                .ok()
                                .and_then(|n| n.checked_sub(1))
                                .filter(|&idx| idx < steps.len() && steps[idx].id.is_none())
                        })
                } else {
                    None
                };

                if parsed_status == Some(ParsedStatus::Deleted) {
                    if let Some(idx) = target_idx {
                        steps.remove(idx);
                    }
                    saw_any = true;
                    source_tool = Some(unwrapped_name);
                    turn_id = tool.turn_id.clone();
                    updated_at_secs = tool.timestamp_secs;
                    continue;
                }

                if let Some(idx) = target_idx {
                    if let Some(ParsedStatus::Status(st)) = parsed_status {
                        steps[idx].status = st;
                    }
                    if let Some(title) = new_title {
                        steps[idx].title = title;
                    }
                    if let Some(af) = new_active {
                        steps[idx].active_form = (af != steps[idx].title).then_some(af);
                    }
                    if let Some(p) = new_priority {
                        steps[idx].priority = Some(p);
                    }
                } else if let Some(title) = new_title {
                    let st = match parsed_status {
                        Some(ParsedStatus::Status(st)) => st,
                        _ => ChecklistStepStatus::Pending,
                    };
                    let af = new_active.filter(|a| a != &title);
                    if let Some(ref tid) = task_id
                        && let Ok(num) = tid.parse::<u64>()
                    {
                        next_auto_id = next_auto_id.max(num.saturating_add(1));
                    }
                    steps.push(ChecklistStep {
                        id: task_id,
                        title,
                        active_form: af,
                        status: st,
                        priority: new_priority,
                    });
                }

                saw_any = true;
                source_tool = Some(unwrapped_name);
                turn_id = tool.turn_id.clone();
                updated_at_secs = tool.timestamp_secs;
            }
        }
    }

    if saw_any && !steps.is_empty() {
        push_checklist_dedup(
            &mut archived,
            SessionChecklist {
                steps,
                explanation,
                source_tool,
                turn_id,
                updated_at_secs,
            },
        );
    }

    archived
}

/// Reduces an ordered list of session `ToolUseRecord`s into the latest
/// canonical `SessionChecklist` state (backward-compatible single-checklist view).
pub fn reduce_checklist_from_tools(tools: &[ToolUseRecord]) -> Option<SessionChecklist> {
    reduce_checklists_from_tools(tools).pop()
}

/// Parses OpenCode's dedicated SQLite `todo` table (`<db_path>#<session_id>`)
/// when present as a fallback or authoritative source.
pub fn parse_opencode_sqlite_checklist(path: &Path) -> Option<SessionChecklist> {
    let raw = path.to_string_lossy();
    let (db_path, session_id) = raw.split_once('#')?;
    let conn = Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()?;

    // Newer OpenCode builds store todos in a dedicated `todo` table.
    let mut stmt = conn
        .prepare(
            "SELECT content, status, priority, position \
             FROM todo \
             WHERE session_id = ?1 \
             ORDER BY position ASC",
        )
        .ok()?;
    let mut rows = stmt.query([session_id]).ok()?;
    let mut steps = Vec::new();
    let mut idx = 0usize;
    while let Ok(Some(row)) = rows.next() {
        let content: String = row.get(0).unwrap_or_default();
        let trimmed = content.trim();
        if trimmed.is_empty() {
            continue;
        }
        let raw_status: String = row.get(1).unwrap_or_default();
        let ParsedStatus::Status(status) = parse_status_str(&raw_status) else {
            continue;
        };
        let priority: Option<String> = row
            .get::<_, Option<String>>(2)
            .ok()
            .flatten()
            .map(|p| p.trim().to_ascii_lowercase())
            .filter(|p| !p.is_empty());
        idx += 1;
        steps.push(ChecklistStep {
            id: Some(idx.to_string()),
            title: trimmed.to_string(),
            active_form: None,
            status,
            priority,
        });
    }
    if steps.is_empty() {
        return None;
    }
    Some(SessionChecklist {
        steps,
        explanation: None,
        source_tool: Some("todowrite".to_string()),
        turn_id: None,
        updated_at_secs: None,
    })
}

/// Computes all chronological per-turn `SessionChecklist` snapshots for
/// `(agent_id, path, tools)` so historical checklists stay preserved inline.
pub fn parse_checklists_for_session(
    agent_id: &str,
    path: &Path,
    tools: &[ToolUseRecord],
) -> Vec<SessionChecklist> {
    let reduced = reduce_checklists_from_tools(tools);
    if !reduced.is_empty() {
        return reduced;
    }
    if agent_id.eq_ignore_ascii_case("opencode")
        && let Some(sqlite_cl) = parse_opencode_sqlite_checklist(path)
    {
        return vec![sqlite_cl];
    }
    Vec::new()
}

/// Computes the canonical latest `SessionChecklist` for `(agent_id, path, tools)`.
pub fn parse_checklist_for_session(
    agent_id: &str,
    path: &Path,
    tools: &[ToolUseRecord],
) -> Option<SessionChecklist> {
    parse_checklists_for_session(agent_id, path, tools).pop()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_tool(
        id: &str,
        name: &str,
        input: serde_json::Value,
        output: Option<&str>,
        turn_id: Option<&str>,
    ) -> ToolUseRecord {
        ToolUseRecord {
            id: id.to_string(),
            name: name.to_string(),
            input: input.to_string(),
            output: output.map(ToString::to_string),
            status: "completed".to_string(),
            turn_id: turn_id.map(ToString::to_string),
            timestamp_secs: Some(1_700_000_000.0),
        }
    }

    #[test]
    fn reduces_antigravity_update_steps_including_done_skipped_failed() {
        let tools = vec![
            make_tool(
                "t1",
                "update_steps",
                serde_json::json!({
                    "steps": [
                        {"title": "Upgrade prompt parser", "status": "done"},
                        {"title": "Redesign prompt card", "status": "in_progress"},
                        {"title": "Wire layered Escape", "status": "in_progress"},
                        {"title": "Add tests", "status": "pending"},
                        {"title": "Skip legacy", "status": "skipped"},
                        {"title": "Blocked step", "status": "failed"}
                    ]
                }),
                None,
                Some("agy-step-10"),
            ),
        ];

        let checklist = reduce_checklist_from_tools(&tools).expect("expected checklist");
        assert_eq!(checklist.steps.len(), 6);
        assert_eq!(checklist.steps[0].status, ChecklistStepStatus::Completed);
        assert_eq!(checklist.steps[1].status, ChecklistStepStatus::InProgress);
        assert_eq!(checklist.steps[2].status, ChecklistStepStatus::InProgress);
        assert_eq!(checklist.steps[3].status, ChecklistStepStatus::Pending);
        assert_eq!(checklist.steps[4].status, ChecklistStepStatus::Skipped);
        assert_eq!(checklist.steps[5].status, ChecklistStepStatus::Failed);
        assert_eq!(checklist.turn_id.as_deref(), Some("agy-step-10"));
    }

    #[test]
    fn reduces_claude_todo_write_and_task_create_update_delete() {
        let tools = vec![
            make_tool(
                "c1",
                "TaskCreate",
                serde_json::json!({"subject": "Discarded draft"}),
                Some("Task #1 created successfully"),
                Some("turn-1"),
            ),
            make_tool(
                "c2",
                "TaskCreate",
                serde_json::json!({"subject": "Ship fix", "activeForm": "Shipping fix"}),
                Some("Task #2 created successfully"),
                Some("turn-1"),
            ),
            make_tool(
                "c3",
                "TaskCreate",
                serde_json::json!({"subject": "Verify tests"}),
                Some("Task #3 created successfully"),
                Some("turn-1"),
            ),
            make_tool(
                "u1",
                "TaskUpdate",
                serde_json::json!({"taskId": "1", "status": "deleted"}),
                None,
                Some("turn-1"),
            ),
            make_tool(
                "u2",
                "TaskUpdate",
                serde_json::json!({"taskId": "2", "status": "in_progress"}),
                None,
                Some("turn-1"),
            ),
            make_tool(
                "u3",
                "TaskUpdate",
                serde_json::json!({"taskId": "3", "status": "completed"}),
                None,
                Some("turn-1"),
            ),
        ];

        let checklist = reduce_checklist_from_tools(&tools).expect("expected checklist");
        assert_eq!(checklist.steps.len(), 2);
        assert_eq!(checklist.steps[0].id.as_deref(), Some("2"));
        assert_eq!(checklist.steps[0].title, "Ship fix");
        assert_eq!(checklist.steps[0].active_form.as_deref(), Some("Shipping fix"));
        assert_eq!(checklist.steps[0].status, ChecklistStepStatus::InProgress);
        assert_eq!(checklist.steps[1].id.as_deref(), Some("3"));
        assert_eq!(checklist.steps[1].status, ChecklistStepStatus::Completed);
    }

    #[test]
    fn reduces_codex_update_plan_and_explanation() {
        let tools = vec![make_tool(
            "p1",
            "update_plan",
            serde_json::json!({
                "explanation": "Finished analysis, now implementing fix",
                "plan": [
                    {"step": "Analyze codebase", "status": "completed"},
                    {"step": "Implement parser", "status": "in_progress"},
                    {"step": "Run cargo test", "status": "pending"}
                ]
            }),
            None,
            Some("codex-turn-1"),
        )];

        let checklist = reduce_checklist_from_tools(&tools).expect("expected checklist");
        assert_eq!(
            checklist.explanation.as_deref(),
            Some("Finished analysis, now implementing fix")
        );
        assert_eq!(checklist.steps.len(), 3);
        assert_eq!(checklist.steps[0].title, "Analyze codebase");
        assert_eq!(checklist.steps[1].status, ChecklistStepStatus::InProgress);
    }

    #[test]
    fn reduces_cursor_todo_write_with_merge_upsert() {
        let tools = vec![
            make_tool(
                "cur1",
                "todo_write",
                serde_json::json!({
                    "merge": false,
                    "todos": [
                        {"id": "a", "content": "Inspect API", "status": "completed"},
                        {"id": "b", "content": "Patch view", "status": "todo"}
                    ]
                }),
                None,
                Some("cursor-turn-1"),
            ),
            make_tool(
                "cur2",
                "updateTodosToolCall",
                serde_json::json!({
                    "merge": true,
                    "todos": [
                        {"id": "b", "content": "Patch view", "status": "in_progress"},
                        {"id": "c", "content": "Add tests", "status": "todo"}
                    ]
                }),
                None,
                Some("cursor-turn-1"),
            ),
        ];

        let checklist = reduce_checklist_from_tools(&tools).expect("expected checklist");
        assert_eq!(checklist.steps.len(), 3);
        assert_eq!(checklist.steps[0].status, ChecklistStepStatus::Completed);
        assert_eq!(checklist.steps[1].status, ChecklistStepStatus::InProgress);
        assert_eq!(checklist.steps[2].status, ChecklistStepStatus::Pending);
    }

    #[test]
    fn reduces_gemini_write_todos_and_opencode_todowrite() {
        let gemini_tools = vec![make_tool(
            "g1",
            "write_todos",
            serde_json::json!({
                "todos": [
                    {"description": "Create tsconfig", "status": "completed"},
                    {"description": "Rename files", "status": "in_progress"},
                    {"description": "Skipped item", "status": "cancelled"},
                    {"description": "Blocked item", "status": "blocked"}
                ]
            }),
            None,
            None,
        )];
        let g = reduce_checklist_from_tools(&gemini_tools).unwrap();
        assert_eq!(g.steps.len(), 4);
        assert_eq!(g.steps[0].title, "Create tsconfig");
        assert_eq!(g.steps[2].status, ChecklistStepStatus::Skipped);
        assert_eq!(g.steps[3].status, ChecklistStepStatus::Failed);

        let oc_tools = vec![make_tool(
            "o1",
            "todowrite",
            serde_json::json!({
                "todos": [
                    {"id": "1", "content": "Init config", "status": "completed", "priority": "high"},
                    {"id": "2", "content": "Build UI", "status": "in_progress", "priority": "medium"}
                ]
            }),
            None,
            None,
        )];
        let oc = reduce_checklist_from_tools(&oc_tools).unwrap();
        assert_eq!(oc.steps.len(), 2);
        assert_eq!(oc.steps[0].priority.as_deref(), Some("high"));
        assert_eq!(oc.steps[1].status, ChecklistStepStatus::InProgress);
    }

    #[test]
    fn summarizes_checklist_tools_cleanly() {
        let meta = summarize_checklist_tool(
            "update_steps",
            r#"{"steps":[{"title":"Step A","status":"done"},{"title":"Step B","status":"in_progress"}]}"#,
        )
        .unwrap();
        assert_eq!(meta.kind, "replace");
        assert_eq!(meta.completed, 1);
        assert_eq!(meta.total, 2);
        assert_eq!(meta.active_title.as_deref(), Some("Step B"));

        let update_meta = summarize_checklist_tool(
            "TaskUpdate",
            r#"{"taskId":"2","status":"completed"}"#,
        )
        .unwrap();
        assert_eq!(update_meta.kind, "update");
        assert_eq!(update_meta.task_id.as_deref(), Some("2"));
        assert_eq!(update_meta.status, Some(ChecklistStepStatus::Completed));

        // ExitPlanMode is an approval prompt, never a checklist.
        assert!(!is_checklist_tool_name("ExitPlanMode"));
        assert!(summarize_checklist_tool("ExitPlanMode", r#"{"plan":"done"}"#).is_none());
    }

    #[test]
    fn handles_peer_discovered_edge_cases_cursor_enums_failed_calls_acp_and_todoread() {
        // 1. Cursor protobuf enum statuses (`TODO_STATUS_*`) from Vibe Kanban's cursor executor
        let cursor_proto = vec![make_tool(
            "cp1",
            "updateTodosToolCall",
            serde_json::json!({
                "todos": [
                    {"id": "1", "content": "Inspect", "status": "TODO_STATUS_COMPLETED"},
                    {"id": "2", "content": "Patch", "status": "TODO_STATUS_IN_PROGRESS"},
                    {"id": "3", "content": "Skip", "status": "TODO_STATUS_CANCELLED"},
                    {"id": "4", "content": "Wait", "status": "TODO_STATUS_PENDING"}
                ]
            }),
            None,
            None,
        )];
        let cl = reduce_checklist_from_tools(&cursor_proto).unwrap();
        assert_eq!(cl.steps[0].status, ChecklistStepStatus::Completed);
        assert_eq!(cl.steps[1].status, ChecklistStepStatus::InProgress);
        assert_eq!(cl.steps[2].status, ChecklistStepStatus::Skipped);
        assert_eq!(cl.steps[3].status, ChecklistStepStatus::Pending);

        // 2. Orca guards: failed calls, in-flight empty calls, and malformed non-empty arrays
        //    must never overwrite the previous valid checklist; explicit completed `[]` clears it.
        let mut guarded = cursor_proto.clone();
        guarded.push(ToolUseRecord {
            id: "failed1".into(),
            name: "update_steps".into(),
            input: r#"{"steps":[{"title":"Bad","status":"failed"}]}"#.into(),
            output: Some("Tool rejected".into()),
            status: "failed".into(),
            turn_id: None,
            timestamp_secs: None,
        });
        guarded.push(ToolUseRecord {
            id: "running_empty".into(),
            name: "update_steps".into(),
            input: r#"{"steps":[]}"#.into(),
            output: None,
            status: "running".into(),
            turn_id: None,
            timestamp_secs: None,
        });
        guarded.push(make_tool(
            "malformed",
            "update_steps",
            serde_json::json!({"steps": [{"status": "done"}]}),
            None,
            None,
        ));
        let preserved = reduce_checklist_from_tools(&guarded).unwrap();
        assert_eq!(preserved.steps.len(), 4);
        assert_eq!(preserved.steps[0].title, "Inspect");

        guarded.push(make_tool(
            "clear_now",
            "update_steps",
            serde_json::json!({"steps": []}),
            None,
            None,
        ));
        assert!(reduce_checklist_from_tools(&guarded).is_none());

        // 3. ACP nested `plan: { type: "items", entries: [...] }` and `plan_removed`
        let acp_tools = vec![
            make_tool(
                "acp1",
                "plan_update",
                serde_json::json!({
                    "plan": {
                        "type": "items",
                        "planId": "p1",
                        "entries": [
                            {"content": "Read spec", "status": "completed", "priority": "high"},
                            {"content": "Ship patch", "status": "inProgress", "priority": "medium"}
                        ]
                    }
                }),
                None,
                None,
            ),
        ];
        let acp = reduce_checklist_from_tools(&acp_tools).unwrap();
        assert_eq!(acp.steps.len(), 2);
        assert_eq!(acp.steps[0].title, "Read spec");
        assert_eq!(acp.steps[1].status, ChecklistStepStatus::InProgress);

        let mut acp_removed = acp_tools;
        acp_removed.push(make_tool("acp2", "plan_removed", serde_json::json!({"planId": "p1"}), None, None));
        assert!(reduce_checklist_from_tools(&acp_removed).is_none());

        // 4. OpenCode `todoread` recovers snapshot from tool output JSON
        let todoread_tools = vec![make_tool(
            "tr1",
            "todoread",
            serde_json::json!({}),
            Some(r#"{"todos":[{"content":"Resume task","status":"in_progress"}]}"#),
            None,
        )];
        let tr = reduce_checklist_from_tools(&todoread_tools).unwrap();
        assert_eq!(tr.steps.len(), 1);
        assert_eq!(tr.steps[0].title, "Resume task");
        assert_eq!(tr.steps[0].status, ChecklistStepStatus::InProgress);

        // 5. Codex `exec --json` `todo_list` stream item + OpenCode `todo.updated` stream event
        let registry = crate::drivers::AgentRegistry::load_embedded().unwrap();
        let mut codex_dec = registry.driver("codex").unwrap().create_stream_decoder();
        let codex_evs = codex_dec.push_line(
            r#"{"type":"item.updated","item":{"id":"tl_1","type":"todo_list","items":[{"text":"Audit peers","completed":true},{"text":"Fix gaps","completed":false}]}}"#,
        );
        assert!(codex_evs.iter().any(|ev| matches!(
            ev,
            crate::ir::CanonicalEvent::Activity { activity } if activity.name == "update_plan"
        )));
        let codex_activities = codex_dec.finish("").activities;
        let codex_records: Vec<ToolUseRecord> = codex_activities
            .iter()
            .map(|a| ToolUseRecord {
                id: a.id.clone(),
                name: a.name.clone(),
                input: a.input.clone(),
                output: a.output.clone(),
                status: a.status.clone(),
                turn_id: None,
                timestamp_secs: None,
            })
            .collect();
        let codex_cl = reduce_checklist_from_tools(&codex_records).unwrap();
        assert_eq!(codex_cl.steps.len(), 2);
        assert_eq!(codex_cl.steps[0].status, ChecklistStepStatus::Completed);
        assert_eq!(codex_cl.steps[1].status, ChecklistStepStatus::Pending);

        let mut oc_dec = registry.driver("opencode").unwrap().create_stream_decoder();
        let oc_evs = oc_dec.push_line(
            r#"{"type":"todo.updated","properties":{"todos":[{"id":"1","content":"Run tests","status":"in_progress","priority":"high"}]}}"#,
        );
        assert!(oc_evs.iter().any(|ev| matches!(
            ev,
            crate::ir::CanonicalEvent::Activity { activity } if activity.name == "todowrite"
        )));
    }

    #[test]
    fn preserves_completed_turn_checklist_when_later_turn_creates_new_checklist() {
        let tools = vec![
            make_tool(
                "1",
                "update_steps",
                serde_json::json!({"steps": [
                    {"title": "Check git", "status": "done"},
                    {"title": "Build iOS", "status": "done"}
                ]}),
                None,
                Some("turn-1"),
            ),
            make_tool(
                "2",
                "update_steps",
                serde_json::json!({"steps": [
                    {"title": "Fix Alt+M", "status": "in_progress"},
                    {"title": "Add steer button", "status": "pending"}
                ]}),
                None,
                Some("turn-3"),
            ),
        ];

        let all = reduce_checklists_from_tools(&tools);
        assert_eq!(all.len(), 2);
        assert_eq!(all[0].turn_id.as_deref(), Some("turn-1"));
        assert_eq!(all[0].steps[0].title, "Check git");
        assert_eq!(all[1].turn_id.as_deref(), Some("turn-3"));
        assert_eq!(all[1].steps[0].title, "Fix Alt+M");
    }

    #[test]
    fn moves_unfinished_continuing_checklist_forward_without_duplicate() {
        let tools = vec![
            make_tool(
                "1",
                "update_steps",
                serde_json::json!({"steps": [
                    {"title": "Inspect", "status": "done"},
                    {"title": "Implement", "status": "in_progress"}
                ]}),
                None,
                Some("turn-1"),
            ),
            make_tool(
                "2",
                "update_steps",
                serde_json::json!({"steps": [
                    {"title": "Inspect", "status": "done"},
                    {"title": "Implement", "status": "done"}
                ]}),
                None,
                Some("turn-2"),
            ),
        ];

        let all = reduce_checklists_from_tools(&tools);
        assert_eq!(all.len(), 1);
        assert_eq!(all[0].turn_id.as_deref(), Some("turn-2"));
        assert_eq!(all[0].steps[1].status, ChecklistStepStatus::Completed);
    }
}
