use std::path::Path;

use crate::driver::json_non_empty_str;

const CLAUDE_LOCAL_UI_COMMANDS: &[&str] = &[
    "/add-dir",
    "/agents",
    "/allowed-tools",
    "/bug",
    "/clear",
    "/color",
    "/compact",
    "/config",
    "/context",
    "/copy",
    "/cost",
    "/diff",
    "/doctor",
    "/effort",
    "/exit",
    "/export",
    "/extra-usage",
    "/fast",
    "/feedback",
    "/fork",
    "/help",
    "/hooks",
    "/ide",
    "/keybindings",
    "/login",
    "/logout",
    "/mcp",
    "/memory",
    "/model",
    "/output-style",
    "/permissions",
    "/plugin",
    "/privacy-settings",
    "/quit",
    "/rate-limit-options",
    "/release-notes",
    "/rename",
    "/resume",
    "/rewind",
    "/sandbox",
    "/stats",
    "/status",
    "/statusline",
    "/stickers",
    "/tasks",
    "/terminal-setup",
    "/theme",
    "/todos",
    "/upgrade",
    "/usage",
    "/vim",
    "/voice",
    "/worktree",
];

const CLAUDE_PROMPT_CAPABLE_LOCAL_COMMANDS: &[&str] = &["/plan"];

const NON_HUMAN_PROMPT_SOURCES: &[&str] = &[
    "system",
    "sdk",
    "internal",
    "tool",
    "hook",
    "task_notification",
    "task-notification",
    "peer",
    "synthetic",
    "subagent",
    "agent",
    "cron",
    "schedule",
    "notification",
];

const HUMAN_PROMPT_SOURCES: &[&str] = &[
    "typed",
    "queued",
    "suggestion_accepted",
    "human",
    "user",
    "interactive",
    "cli",
    "tui",
    "gui",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PromptProvenance {
    Human,
    NonHuman,
    Unspecified,
}

pub fn user_prompt_provenance(json: &serde_json::Value) -> PromptProvenance {
    let mut has_provenance = false;
    let mut explicit_human_origin = false;

    if let Some(origin) = json.get("origin") {
        has_provenance = true;
        let kind = origin.get("kind").and_then(|v| v.as_str());
        if kind != Some("human") {
            return PromptProvenance::NonHuman;
        }
        explicit_human_origin = true;
    }

    if let Some(turn_origin) = json.get("turnOrigin").and_then(|v| v.as_str()) {
        has_provenance = true;
        if turn_origin != "human" {
            return PromptProvenance::NonHuman;
        }
    }

    if let Some(prompt_source) = json.get("promptSource").and_then(|v| v.as_str()) {
        has_provenance = true;
        let normalized = prompt_source.trim().to_ascii_lowercase();
        if NON_HUMAN_PROMPT_SOURCES.contains(&normalized.as_str()) {
            return PromptProvenance::NonHuman;
        }
        if !HUMAN_PROMPT_SOURCES.contains(&normalized.as_str()) && !explicit_human_origin {
            return PromptProvenance::NonHuman;
        }
    }

    if has_provenance {
        PromptProvenance::Human
    } else {
        PromptProvenance::Unspecified
    }
}

pub fn extract_xml_tag<'a>(tag: &str, text: &'a str) -> Option<&'a str> {
    let open = format!("<{tag}>");
    let close = format!("</{tag}>");
    let start = text.find(&open)? + open.len();
    let rest = &text[start..];
    let end = rest.find(&close)?;
    Some(&rest[..end])
}

pub fn strip_prompt_wrappers(text: &str) -> String {
    let mut out = text.to_string();
    let mut extracted_query = false;

    for (open, close) in [
        ("<USER_REQUEST>", "</USER_REQUEST>"),
        ("<user_query>", "</user_query>"),
    ] {
        if let Some(start) = out.find(open) {
            let after_open = start + open.len();
            if let Some(rel_end) = out[after_open..].find(close) {
                out = out[after_open..(after_open + rel_end)].to_string();
            } else {
                out = out[after_open..].to_string();
            }
            extracted_query = true;
        }
    }

    if !extracted_query {
        for (open, close) in [
            ("<timestamp>", "</timestamp>"),
            ("<image_files>", "</image_files>"),
            ("<attached_files>", "</attached_files>"),
            ("<user_info>", "</user_info>"),
        ] {
            while let Some(start) = out.find(open) {
                let after_open = start + open.len();
                let Some(rel_end) = out[after_open..].find(close) else {
                    break;
                };
                let end = after_open + rel_end + close.len();
                out.replace_range(start..end, "");
            }
        }
    }

    out.trim().to_string()
}

fn parse_claude_command_envelope(trimmed: &str) -> Option<(String, Option<String>)> {
    if !trimmed.starts_with("<command-name>") && !trimmed.starts_with("<command-message>") {
        return None;
    }
    let raw_name = extract_xml_tag("command-name", trimmed)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            extract_xml_tag("command-message", trimmed)
                .map(str::trim)
                .filter(|s| !s.is_empty())
        })?;
    let name = if raw_name.starts_with('/') {
        raw_name.to_string()
    } else {
        format!("/{raw_name}")
    };
    let args = extract_xml_tag("command-args", trimmed)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);
    Some((name, args))
}

fn is_local_only_claude_command(name: &str, args: Option<&str>) -> bool {
    let lower = name.to_ascii_lowercase();
    if CLAUDE_LOCAL_UI_COMMANDS.contains(&lower.as_str()) {
        return true;
    }
    if CLAUDE_PROMPT_CAPABLE_LOCAL_COMMANDS.contains(&lower.as_str()) {
        return args.is_none();
    }
    false
}

pub fn is_claude_local_command_text(text: &str) -> bool {
    let trimmed = text.trim();
    if trimmed.starts_with("<local-command-stdout>")
        || trimmed.starts_with("<local-command-stderr>")
        || trimmed.starts_with("<local-command-caveat>")
    {
        return true;
    }
    if let Some((name, args)) = parse_claude_command_envelope(trimmed) {
        return is_local_only_claude_command(&name, args.as_deref());
    }
    false
}

pub fn formatted_claude_slash_command_prompt(text: &str) -> Option<String> {
    let trimmed = text.trim();
    let (name, args) = parse_claude_command_envelope(trimmed)?;
    if is_local_only_claude_command(&name, args.as_deref()) {
        return None;
    }
    match args {
        Some(a) if !a.is_empty() => Some(format!("{name} {a}")),
        _ => Some(name),
    }
}

pub fn is_internal_user_text(text: &str) -> bool {
    let trimmed = text.trim();
    trimmed.starts_with("<task-notification>")
        || trimmed.starts_with("<system-reminder>")
        || trimmed.starts_with("<system_reminder>")
        || trimmed.starts_with("<dynamic_tool_catalog>")
        || trimmed.starts_with("<teammate-message")
        || trimmed.starts_with("[Request interrupted by user")
}

pub fn is_claude_subagent_transcript_path(path: &Path) -> bool {
    let components: Vec<String> = path
        .components()
        .map(|c| c.as_os_str().to_string_lossy().to_string())
        .collect();
    let Some(file_name) = components.last() else {
        return false;
    };
    file_name.starts_with("agent-")
        && file_name.ends_with(".jsonl")
        && components.iter().any(|c| c == "subagents")
}

/// Extracts the visible user turn ID from a Claude JSONL row, matching
/// `ClaudePromptRecordParser.turnID(from:includeSidechain:)`.
pub fn claude_prompt_turn_id(
    json: &serde_json::Value,
    include_sidechain: bool,
) -> Option<String> {
    // 1. Queued human prompt attachment envelope
    if json.get("type").and_then(|v| v.as_str()) == Some("attachment")
        && json.get("renderedRole").and_then(|v| v.as_str()) == Some("system")
        && let Some(att) = json.get("attachment")
        && att.get("type").and_then(|v| v.as_str()) == Some("queued_command")
        && att.get("commandMode").and_then(|v| v.as_str()) == Some("prompt")
        && att.get("humanTurn").and_then(|v| v.as_bool()) == Some(true)
        && att
            .get("origin")
            .and_then(|o| o.get("kind"))
            .and_then(|v| v.as_str())
            == Some("human")
        && let Some(prompt) = att.get("prompt")
        && let Some(turn_id) = json_non_empty_str(json, &["uuid"])
    {
        if has_visible_claude_prompt_content(prompt, true)
            || has_valid_embedded_image_blocks(prompt, att.get("imagePasteIds"))
        {
            return Some(turn_id.to_string());
        }
        return None;
    }

    if json.get("isMeta").and_then(|v| v.as_bool()) == Some(true)
        || (!include_sidechain
            && (json.get("isSidechain").and_then(|v| v.as_bool()) == Some(true)
                || json.get("is_sidechain").and_then(|v| v.as_bool()) == Some(true)))
        || json.get("renderedRole").and_then(|v| v.as_str()) == Some("system")
        || json.get("toolUseResult").is_some_and(|v| !v.is_null())
        || json
            .get("sourceToolAssistantUUID")
            .is_some_and(|v| !v.is_null())
    {
        return None;
    }

    let kind = json.get("type").and_then(|v| v.as_str())?;
    if kind != "user" && kind != "USER_INPUT" {
        return None;
    }
    let provenance = user_prompt_provenance(json);
    if provenance == PromptProvenance::NonHuman && !include_sidechain {
        return None;
    }
    let content = json.get("message")?.get("content")?;
    let turn_id = json_non_empty_str(json, &["promptId", "uuid"])?;
    let is_explicit_human = provenance == PromptProvenance::Human;

    let has_images = has_valid_embedded_image_blocks(content, json.get("imagePasteIds"));
    if has_visible_claude_prompt_content(content, is_explicit_human) || has_images {
        return Some(turn_id.to_string());
    }
    None
}

pub fn claude_visible_prompt_text(content: &serde_json::Value, is_explicit_human: bool) -> String {
    let raw_text = extract_raw_text(content);
    let trimmed = raw_text.trim();
    if trimmed.is_empty() || is_claude_local_command_text(trimmed) {
        return String::new();
    }
    if let Some(formatted) = formatted_claude_slash_command_prompt(trimmed) {
        return formatted;
    }
    let stripped = strip_prompt_wrappers(trimmed);
    if stripped.is_empty() || is_claude_local_command_text(&stripped) {
        return String::new();
    }
    if !is_explicit_human && is_internal_user_text(&stripped) {
        return String::new();
    }
    stripped
}

fn has_visible_claude_prompt_content(content: &serde_json::Value, is_explicit_human: bool) -> bool {
    !claude_visible_prompt_text(content, is_explicit_human).is_empty()
}

fn extract_raw_text(content: &serde_json::Value) -> String {
    if let Some(s) = content.as_str() {
        return s.to_string();
    }
    if let Some(arr) = content.as_array() {
        let mut parts = Vec::new();
        for block in arr {
            if block.get("type").and_then(|v| v.as_str()) == Some("text")
                && let Some(t) = block.get("text").and_then(|v| v.as_str())
            {
                parts.push(t);
            }
        }
        return parts.join("\n");
    }
    String::new()
}

fn has_valid_embedded_image_blocks(
    content: &serde_json::Value,
    paste_ids: Option<&serde_json::Value>,
) -> bool {
    let Some(arr) = content.as_array() else {
        return false;
    };
    let image_blocks: Vec<&serde_json::Value> = arr
        .iter()
        .filter(|b| b.get("type").and_then(|v| v.as_str()) == Some("image"))
        .collect();
    if image_blocks.is_empty() {
        return false;
    }
    let Some(ids) = paste_ids.and_then(|v| v.as_array()) else {
        return false;
    };
    if ids.len() != image_blocks.len() {
        return false;
    }
    image_blocks.iter().any(|b| {
        b.get("source")
            .and_then(|s| s.get("type"))
            .and_then(|v| v.as_str())
            == Some("base64")
    })
}

pub fn has_prompt_text(content: Option<&serde_json::Value>) -> bool {
    let Some(content) = content else {
        return false;
    };
    if let Some(s) = content.as_str() {
        return !s.trim().is_empty();
    }
    if let Some(arr) = content.as_array() {
        return arr.iter().any(|b| {
            b.get("type").and_then(|v| v.as_str()) == Some("text")
                && b.get("text")
                    .and_then(|v| v.as_str())
                    .is_some_and(|s| !s.trim().is_empty())
        });
    }
    false
}
