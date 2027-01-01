use std::collections::HashSet;
use std::path::{Component, Path, PathBuf};

use crate::driver::json_non_empty_str;
use crate::ir::TranscriptAttachment;

pub const MAX_TRANSCRIPT_ATTACHMENTS: usize = 32;
pub const MAX_EMBEDDED_IMAGE_COUNT: usize = 16;
pub const MAX_EMBEDDED_BASE64_CHARS_PER_MESSAGE: usize = 16 * 1024 * 1024;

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

/// Returns true if `text` is a prompt-capable Claude local command (such as `/plan <prompt>`)
/// with non-empty arguments that should remain visible even after `<local-command-caveat>`.
pub fn is_claude_prompt_capable_command_with_args(text: &str) -> bool {
    let trimmed = text.trim();
    let Some((name, args)) = parse_claude_command_envelope(trimmed) else {
        return false;
    };
    let lower = name.to_ascii_lowercase();
    CLAUDE_PROMPT_CAPABLE_LOCAL_COMMANDS.contains(&lower.as_str())
        && args.as_deref().is_some_and(|a| !a.trim().is_empty())
}

/// Returns true if a file extension represents a known video container.
pub fn is_video_extension(ext: &str) -> bool {
    matches!(
        ext.to_ascii_lowercase().as_str(),
        "mp4" | "mov" | "m4v" | "webm" | "mkv" | "avi" | "mpeg" | "mpg" | "ogv" | "3gp" | "ts"
    )
}

/// Returns true if a file extension represents a known image format.
pub fn is_image_extension(ext: &str) -> bool {
    matches!(
        ext.to_ascii_lowercase().as_str(),
        "png"
            | "jpg"
            | "jpeg"
            | "gif"
            | "webp"
            | "bmp"
            | "ico"
            | "heic"
            | "heif"
            | "tif"
            | "tiff"
            | "avif"
            | "svg"
            | "icns"
    )
}

/// Infers `"video"` vs `"image"` media kind from MIME type and file path extension.
pub fn infer_media_kind(path: &str, mime_type: Option<&str>) -> &'static str {
    if let Some(mime) = mime_type {
        let lower = mime.trim().to_ascii_lowercase();
        if lower.starts_with("video/") {
            return "video";
        }
        if lower.starts_with("image/") {
            return "image";
        }
    }
    let ext = Path::new(path)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("");
    if is_video_extension(ext) {
        "video"
    } else {
        "image"
    }
}

/// Resolves a local file reference (`file://...`, absolute path, or relative path with `cwd`)
/// into a lexically standardized absolute filesystem path without touching the disk.
pub fn normalize_local_file_path(raw: &str, cwd: Option<&str>) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.contains('\0') {
        return None;
    }
    let raw_path: String = if let Some(rest) = trimmed.strip_prefix("file://") {
        let path_part = if let Some(after_local) = rest.strip_prefix("localhost/") {
            format!("/{after_local}")
        } else if rest.starts_with('/') {
            rest.to_string()
        } else {
            return None;
        };
        percent_decode_path(&path_part)
    } else if trimmed.starts_with('/') {
        trimmed.to_string()
    } else if let Some(base) = cwd.filter(|c| c.starts_with('/')) {
        format!("{base}/{trimmed}")
    } else {
        return None;
    };

    let mut out = PathBuf::new();
    for comp in Path::new(&raw_path).components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    let normalized = out.to_string_lossy().into_owned();
    if normalized.starts_with('/') && normalized.len() > 1 {
        Some(normalized)
    } else {
        None
    }
}

fn percent_decode_path(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (hex_nibble(bytes[i + 1]), hex_nibble(bytes[i + 2]))
        {
            out.push((hi << 4) | lo);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Parses a `data:image/...;base64,...` URI into an embedded `TranscriptAttachment`.
pub fn parse_data_uri_image_attachment(raw_ref: &str, ordinal: u32) -> Option<TranscriptAttachment> {
    let trimmed = raw_ref.trim();
    let rest = trimmed.strip_prefix("data:")?;
    let (header, encoded) = rest.split_once(',')?;
    let header_lower = header.to_ascii_lowercase();
    if !header_lower.ends_with(";base64") {
        return None;
    }
    let mime = header[..header.len() - ";base64".len()].trim().to_ascii_lowercase();
    if !mime.starts_with("image/") {
        return None;
    }
    let cleaned: String = encoded.chars().filter(|c| !c.is_whitespace()).collect();
    if cleaned.is_empty() || cleaned.len() > MAX_EMBEDDED_BASE64_CHARS_PER_MESSAGE {
        return None;
    }
    Some(TranscriptAttachment {
        ordinal,
        kind: "embedded".to_string(),
        media_kind: "image".to_string(),
        path: None,
        mime_type: Some(mime),
        data_base64: Some(cleaned),
    })
}

/// Extracts Claude embedded base64 image attachments paired with `imagePasteIds`.
pub fn extract_claude_embedded_attachments(
    content: &serde_json::Value,
    paste_ids: Option<&serde_json::Value>,
) -> Vec<TranscriptAttachment> {
    let Some(arr) = content.as_array() else {
        return Vec::new();
    };
    let image_blocks: Vec<&serde_json::Value> = arr
        .iter()
        .filter(|b| b.get("type").and_then(|v| v.as_str()) == Some("image"))
        .collect();
    if image_blocks.is_empty() || image_blocks.len() > MAX_EMBEDDED_IMAGE_COUNT {
        return Vec::new();
    }
    let Some(ids_arr) = paste_ids.and_then(|v| v.as_array()) else {
        return Vec::new();
    };
    if ids_arr.len() != image_blocks.len() {
        return Vec::new();
    }
    let mut parsed_ids: Vec<u32> = Vec::with_capacity(ids_arr.len());
    let mut seen_ids: HashSet<u32> = HashSet::with_capacity(ids_arr.len());
    for item in ids_arr {
        let Some(raw) = item.as_u64().filter(|&n| n > 0 && n <= u32::MAX as u64) else {
            return Vec::new();
        };
        let id = raw as u32;
        if !seen_ids.insert(id) {
            return Vec::new();
        }
        parsed_ids.push(id);
    }

    let mut out = Vec::new();
    let mut total_b64_chars = 0usize;
    for (idx, block) in image_blocks.iter().enumerate() {
        let Some(source) = block.get("source") else {
            continue;
        };
        if source.get("type").and_then(|v| v.as_str()) != Some("base64") {
            continue;
        }
        let Some(media_type) = source
            .get("media_type")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| s.starts_with("image/"))
        else {
            continue;
        };
        let Some(encoded) = source
            .get("data")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        if total_b64_chars.saturating_add(encoded.len()) > MAX_EMBEDDED_BASE64_CHARS_PER_MESSAGE {
            continue;
        }
        total_b64_chars = total_b64_chars.saturating_add(encoded.len());
        out.push(TranscriptAttachment {
            ordinal: parsed_ids[idx],
            kind: "embedded".to_string(),
            media_kind: "image".to_string(),
            path: None,
            mime_type: Some(media_type),
            data_base64: Some(encoded.to_string()),
        });
    }
    out
}

/// Extracts a visible Claude user prompt record (turn ID, visible text, embedded
/// attachments, and optional override timestamp) matching `ClaudePromptRecordParser`.
pub struct ClaudePromptRecord {
    pub turn_id: String,
    pub text: String,
    pub attachments: Vec<TranscriptAttachment>,
    pub attachment_timestamp: Option<serde_json::Value>,
}

pub fn extract_claude_prompt_record(
    json: &serde_json::Value,
    include_sidechain: bool,
) -> Option<ClaudePromptRecord> {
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
        let text = claude_visible_prompt_text(prompt, true);
        let attachments = extract_claude_embedded_attachments(prompt, att.get("imagePasteIds"));
        if !text.is_empty() || !attachments.is_empty() {
            return Some(ClaudePromptRecord {
                turn_id: turn_id.to_string(),
                text,
                attachments,
                attachment_timestamp: att.get("timestamp").cloned(),
            });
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
    let is_explicit_human = provenance == PromptProvenance::Human;
    let text = claude_visible_prompt_text(content, is_explicit_human);
    let attachments = extract_claude_embedded_attachments(content, json.get("imagePasteIds"));
    if text.is_empty() && attachments.is_empty() {
        return None;
    }
    let turn_id = json_non_empty_str(json, &["promptId", "uuid"])
        .map(ToString::to_string)
        .unwrap_or_default();
    Some(ClaudePromptRecord {
        turn_id,
        text,
        attachments,
        attachment_timestamp: None,
    })
}

/// Extracts Cursor's numbered absolute media paths from `<image_files>`,
/// `<video_files>`, and `<media_files>` envelopes without touching disk.
pub fn extract_cursor_prompt_attachments(raw_prompt: &str) -> Vec<TranscriptAttachment> {
    let mut result = Vec::new();
    let mut seen_paths: HashSet<String> = HashSet::new();
    let mut seen_ordinals: HashSet<u32> = HashSet::new();

    for tag in ["image_files", "video_files", "media_files"] {
        let open_tag = format!("<{tag}>");
        let close_tag = format!("</{tag}>");
        let mut cursor = raw_prompt;
        while result.len() < MAX_TRANSCRIPT_ATTACHMENTS {
            let Some(start) = cursor.find(&open_tag) else {
                break;
            };
            let after_open = &cursor[start + open_tag.len()..];
            let Some(end) = after_open.find(&close_tag) else {
                break;
            };
            let body = &after_open[..end];
            for raw_line in body.lines() {
                if result.len() >= MAX_TRANSCRIPT_ATTACHMENTS {
                    break;
                }
                let line = raw_line.trim();
                let Some((num_str, rest)) = line.split_once('.') else {
                    continue;
                };
                if !rest.starts_with(char::is_whitespace) {
                    continue;
                }
                let Ok(ordinal) = num_str.trim().parse::<u32>() else {
                    continue;
                };
                if ordinal == 0 || !seen_ordinals.insert(ordinal) {
                    continue;
                }
                let raw_path = rest.trim();
                let Some(norm_path) = normalize_local_file_path(raw_path, None) else {
                    seen_ordinals.remove(&ordinal);
                    continue;
                };
                if !seen_paths.insert(norm_path.clone()) {
                    seen_ordinals.remove(&ordinal);
                    continue;
                }
                let media_kind = if tag == "video_files" {
                    "video"
                } else {
                    infer_media_kind(&norm_path, None)
                };
                result.push(TranscriptAttachment {
                    ordinal,
                    kind: "file".to_string(),
                    media_kind: media_kind.to_string(),
                    path: Some(norm_path),
                    mime_type: None,
                    data_base64: None,
                });
            }
            cursor = &after_open[end + close_tag.len()..];
        }
    }

    result
}
