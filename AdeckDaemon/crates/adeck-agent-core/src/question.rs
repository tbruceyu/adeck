//! Canonical cross-Agent pending user-question reducer.
//!
//! Normalizes interactive user-question tool calls across supported CLI Agents
//! into a single `PendingQuestion` model served by `AdeckDaemon`:
//! - Antigravity (`agy`): `ask_question` (`questions: [{question, options, is_multi_select}]`)
//! - Claude Code: `AskUserQuestion` (`questions: [{header, question, options: [{label, description}], multiSelect}]`)
//! - Codex / TraeCLI: `request_user_input` (`questions: [{id, header, question, options, multiSelect}]`)
//! - Cursor CLI: `askQuestion` (`questions: [{id, prompt, options, allowMultiple}]`)
//! - Gemini CLI: `ask_user` (`questions: [{question, header, type, options, multiSelect}]`)
//! - OpenCode: `question` (`questions: [{question, header, options, multiple}]`)
//!
//! Runs directly on the full untruncated `ToolUseRecord` inputs inside
//! `adeck-agent-core` (including Antigravity `transcript_full.jsonl` recovery),
//! so long multi-question option payloads are never clipped by wire-level
//! `MAX_TOOL_INPUT_CHARS` limits.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::tools::ToolUseRecord;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PendingQuestionOption {
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PendingQuestionItem {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub header: Option<String>,
    pub question: String,
    #[serde(default)]
    pub options: Vec<PendingQuestionOption>,
    #[serde(default)]
    pub is_multi_select: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PendingQuestion {
    pub tool_id: String,
    pub tool_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    pub items: Vec<PendingQuestionItem>,
}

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

/// Returns true when `raw_name` is an interactive user-question tool call.
pub fn is_question_tool_name(raw_name: &str) -> bool {
    matches!(
        strip_tool_namespace(raw_name).as_str(),
        "askquestion" | "askuserquestion" | "requestuserinput" | "askuser" | "question"
    )
}

fn parse_json_value(raw: &str) -> Option<Value> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    serde_json::from_str::<Value>(trimmed).ok()
}

fn first_non_empty_str<'a>(
    obj: &'a serde_json::Map<String, Value>,
    keys: &[&str],
) -> Option<&'a str> {
    for key in keys {
        if let Some(s) = obj.get(*key).and_then(Value::as_str) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return Some(trimmed);
            }
        }
    }
    None
}

fn unwrap_tool_name_and_args(raw_name: &str, raw_input: &str) -> (String, Option<Value>) {
    let parsed_input = parse_json_value(raw_input);
    if strip_tool_namespace(raw_name) == "calldynamictool"
        && let Some(obj) = parsed_input.as_ref().and_then(Value::as_object)
        && let Some(dyn_name) = first_non_empty_str(obj, &["toolName", "tool_name", "name"])
    {
        let dyn_name_owned = dyn_name.to_string();
        let nested = obj
            .get("arguments")
            .or_else(|| obj.get("input"))
            .and_then(|v| match v {
                Value::String(s) => parse_json_value(s),
                other => Some(other.clone()),
            })
            .or(parsed_input);
        return (dyn_name_owned, nested);
    }
    (raw_name.trim().to_string(), parsed_input)
}

fn parse_option(raw: &Value) -> Option<PendingQuestionOption> {
    match raw {
        Value::String(s) => {
            let label = s.trim();
            if label.is_empty() {
                return None;
            }
            Some(PendingQuestionOption {
                label: label.to_string(),
                description: None,
            })
        }
        Value::Object(obj) => {
            let label = first_non_empty_str(obj, &["label", "title", "value", "text", "name"])?;
            let description =
                first_non_empty_str(obj, &["description", "detail", "subtitle", "help"])
                    .map(ToString::to_string);
            Some(PendingQuestionOption {
                label: label.to_string(),
                description,
            })
        }
        _ => None,
    }
}

fn parse_single_question(obj: &serde_json::Map<String, Value>) -> Option<PendingQuestionItem> {
    let question = first_non_empty_str(obj, &["question", "prompt", "title"])?;
    let header = first_non_empty_str(obj, &["header", "topic", "section"]).map(ToString::to_string);
    let is_multi_select = obj
        .get("is_multi_select")
        .or_else(|| obj.get("multiSelect"))
        .or_else(|| obj.get("multi_select"))
        .or_else(|| obj.get("allow_multiple"))
        .or_else(|| obj.get("allowMultiple"))
        .or_else(|| obj.get("multiple"))
        .and_then(Value::as_bool)
        .unwrap_or(false);

    let raw_options = obj.get("options").or_else(|| obj.get("choices"));
    let parsed_options_value: Option<Value> = match raw_options {
        Some(Value::String(s)) => parse_json_value(s),
        Some(other) => Some(other.clone()),
        None => None,
    };
    let mut options: Vec<PendingQuestionOption> = parsed_options_value
        .as_ref()
        .and_then(Value::as_array)
        .map(|arr| arr.iter().filter_map(parse_option).collect())
        .unwrap_or_default();

    // Synthesize standard Yes/No choices for Gemini CLI `ask_user` `type: "yesno"`
    // prompts when the tool schema omits an explicit `options` array.
    if options.is_empty()
        && let Some(kind) = first_non_empty_str(obj, &["type", "kind", "input_type"])
        && matches!(
            kind.to_ascii_lowercase().as_str(),
            "yesno" | "yes_no" | "yes-no" | "boolean" | "confirm"
        )
    {
        options = vec![
            PendingQuestionOption {
                label: "Yes".to_string(),
                description: None,
            },
            PendingQuestionOption {
                label: "No".to_string(),
                description: None,
            },
        ];
    }

    Some(PendingQuestionItem {
        header,
        question: question.to_string(),
        options,
        is_multi_select,
    })
}

/// Parses structured question items from a question tool's JSON argument object.
pub fn parse_question_items_from_value(value: &Value) -> Vec<PendingQuestionItem> {
    let Some(obj) = value.as_object() else {
        return Vec::new();
    };
    if let Some(raw_questions) = obj.get("questions") {
        let questions_val = match raw_questions {
            Value::String(s) => parse_json_value(s),
            other => Some(other.clone()),
        };
        if let Some(arr) = questions_val.as_ref().and_then(Value::as_array) {
            let items: Vec<PendingQuestionItem> = arr
                .iter()
                .filter_map(|entry| entry.as_object().and_then(parse_single_question))
                .collect();
            if !items.is_empty() {
                return items;
            }
        }
    }
    parse_single_question(obj).into_iter().collect()
}

fn tool_is_unanswered(tool: &ToolUseRecord) -> bool {
    let status = tool.status.trim().to_ascii_lowercase();
    if matches!(status.as_str(), "running" | "in_progress" | "pending") {
        return true;
    }
    if status == "failed" || status == "error" {
        return false;
    }
    tool.output
        .as_deref()
        .map(str::trim)
        .unwrap_or("")
        .is_empty()
}

/// Extracts the active pending interactive user question from `tools`, scoped
/// strictly to the latest turn so answered or superseded prompts never resurface.
pub fn extract_pending_question(tools: &[ToolUseRecord]) -> Option<PendingQuestion> {
    if tools.is_empty() {
        return None;
    }
    let latest_turn_id = tools.iter().rev().find_map(|t| t.turn_id.as_deref());

    for tool in tools.iter().rev() {
        if let Some(latest_tid) = latest_turn_id
            && tool.turn_id.as_deref() != Some(latest_tid)
        {
            break;
        }
        let (unwrapped_name, unwrapped_args) = unwrap_tool_name_and_args(&tool.name, &tool.input);
        if !is_question_tool_name(&unwrapped_name) {
            continue;
        }
        if !tool_is_unanswered(tool) {
            // The latest question tool in the active turn already has a result.
            return None;
        }
        let args = unwrapped_args?;
        let items = parse_question_items_from_value(&args);
        if items.is_empty() {
            continue;
        }
        return Some(PendingQuestion {
            tool_id: tool.id.clone(),
            tool_name: unwrapped_name,
            turn_id: tool.turn_id.clone(),
            items,
        });
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_antigravity_multi_question_payload_with_stringified_array() {
        let input = serde_json::json!({
            "questions": serde_json::json!([
                {
                    "is_multi_select": false,
                    "question": "Which repos should be squashed?",
                    "options": ["(Recommended) Public repo only", "Both public and private"]
                },
                {
                    "is_multi_select": true,
                    "question": "Which artifacts should be rebuilt?",
                    "options": ["macOS DMG", "Linux musl daemon", "Sparkle appcast"]
                }
            ]).to_string()
        })
        .to_string();

        let tools = vec![ToolUseRecord {
            id: "agy-tool-650-0".to_string(),
            name: "default_api:ask_question".to_string(),
            input,
            output: None,
            status: "running".to_string(),
            turn_id: Some("agy-step-640".to_string()),
            timestamp_secs: Some(1_700_000_000.0),
        }];

        let pending = extract_pending_question(&tools).expect("expected pending question");
        assert_eq!(pending.tool_id, "agy-tool-650-0");
        assert_eq!(pending.turn_id.as_deref(), Some("agy-step-640"));
        assert_eq!(pending.items.len(), 2);
        assert!(!pending.items[0].is_multi_select);
        assert_eq!(pending.items[0].options.len(), 2);
        assert!(pending.items[1].is_multi_select);
        assert_eq!(pending.items[1].options.len(), 3);
    }

    #[test]
    fn extracts_claude_ask_user_question_and_clears_when_answered_or_superseded() {
        let input = serde_json::json!({
            "questions": [{
                "header": "Deployment",
                "question": "Deploy live after commit?",
                "multiSelect": false,
                "options": [
                    {"label": "Commit only", "description": "Push to main without deploying"},
                    {"label": "Commit and deploy", "description": "Run deploy.sh website"}
                ]
            }]
        })
        .to_string();

        let unanswered = vec![ToolUseRecord {
            id: "toolu_1".to_string(),
            name: "AskUserQuestion".to_string(),
            input: input.clone(),
            output: None,
            status: "running".to_string(),
            turn_id: Some("turn-1".to_string()),
            timestamp_secs: None,
        }];
        let pending = extract_pending_question(&unanswered).expect("expected Claude question");
        assert_eq!(pending.items[0].header.as_deref(), Some("Deployment"));
        assert_eq!(
            pending.items[0].options[0].description.as_deref(),
            Some("Push to main without deploying")
        );

        let answered = vec![ToolUseRecord {
            id: "toolu_1".to_string(),
            name: "AskUserQuestion".to_string(),
            input: input.clone(),
            output: Some("User selected: Commit only".to_string()),
            status: "completed".to_string(),
            turn_id: Some("turn-1".to_string()),
            timestamp_secs: None,
        }];
        assert!(extract_pending_question(&answered).is_none());

        let superseded = vec![
            unanswered[0].clone(),
            ToolUseRecord {
                id: "toolu_2".to_string(),
                name: "Bash".to_string(),
                input: r#"{"command":"echo ok"}"#.to_string(),
                output: Some("ok".to_string()),
                status: "completed".to_string(),
                turn_id: Some("turn-2".to_string()),
                timestamp_secs: None,
            },
        ];
        assert!(extract_pending_question(&superseded).is_none());
    }

    #[test]
    fn extracts_cursor_gemini_and_opencode_question_variants() {
        // Cursor CLI `askQuestion` uses `prompt` and camelCase `allowMultiple`.
        let cursor_tools = vec![ToolUseRecord {
            id: "cursor-q1".to_string(),
            name: "AskQuestion".to_string(),
            input: serde_json::json!({
                "title": "Clarifying Questions",
                "questions": [{
                    "id": "q1",
                    "prompt": "Which platforms should we update?",
                    "allowMultiple": true,
                    "options": [
                        {"id": "mac", "label": "macOS"},
                        {"id": "ios", "label": "iOS"}
                    ]
                }]
            })
            .to_string(),
            output: None,
            status: "completed".to_string(),
            turn_id: Some("cursor-turn-1".to_string()),
            timestamp_secs: None,
        }];
        let cursor_pq = extract_pending_question(&cursor_tools).expect("cursor question");
        assert_eq!(cursor_pq.items.len(), 1);
        assert_eq!(cursor_pq.items[0].question, "Which platforms should we update?");
        assert!(cursor_pq.items[0].is_multi_select);
        assert_eq!(cursor_pq.items[0].options.len(), 2);

        // Gemini CLI `ask_user` supports `type: "yesno"` (synthesizing Yes/No) and `type: "text"`.
        let gemini_tools = vec![ToolUseRecord {
            id: "gem-q1".to_string(),
            name: "ask_user".to_string(),
            input: serde_json::json!({
                "questions": [
                    {
                        "header": "Tests",
                        "question": "Run integration tests?",
                        "type": "yesno"
                    },
                    {
                        "header": "Branch",
                        "question": "Target branch name?",
                        "type": "text"
                    }
                ]
            })
            .to_string(),
            output: None,
            status: "running".to_string(),
            turn_id: Some("gem-turn-1".to_string()),
            timestamp_secs: None,
        }];
        let gemini_pq = extract_pending_question(&gemini_tools).expect("gemini question");
        assert_eq!(gemini_pq.items.len(), 2);
        assert_eq!(
            gemini_pq.items[0]
                .options
                .iter()
                .map(|o| o.label.as_str())
                .collect::<Vec<_>>(),
            vec!["Yes", "No"]
        );
        assert!(gemini_pq.items[1].options.is_empty());

        // OpenCode built-in `question` tool uses `multiple: true`.
        let opencode_tools = vec![ToolUseRecord {
            id: "oc-q1".to_string(),
            name: "question".to_string(),
            input: serde_json::json!({
                "questions": [{
                    "header": "Targets",
                    "question": "Select build targets",
                    "multiple": true,
                    "options": [
                        {"label": "Debug", "description": "Fast local build"},
                        {"label": "Release", "description": "Optimized binary"}
                    ]
                }]
            })
            .to_string(),
            output: None,
            status: "running".to_string(),
            turn_id: Some("msg-1".to_string()),
            timestamp_secs: None,
        }];
        let opencode_pq = extract_pending_question(&opencode_tools).expect("opencode question");
        assert_eq!(opencode_pq.tool_name, "question");
        assert!(opencode_pq.items[0].is_multi_select);
        assert_eq!(opencode_pq.items[0].options.len(), 2);
    }
}
