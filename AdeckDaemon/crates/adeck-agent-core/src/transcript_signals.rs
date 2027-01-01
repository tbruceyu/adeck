use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::prompt_helpers::{
    PromptProvenance, claude_visible_prompt_text, is_claude_subagent_transcript_path,
    strip_prompt_wrappers, user_prompt_provenance,
};

/// Latest runtime signals (model, display label, effort, permission mode) extracted
/// from the tail of a Claude Code or Codex/TraeCli session JSONL transcript.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct TranscriptSignals {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
}

/// Model option loaded from a CLI's local config or model cache.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LiveModelOption {
    pub id: String,
    pub display_name: String,
    pub subtitle: String,
    /// `"primary"` or `"gateway"`.
    pub group: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub supported_efforts: Option<Vec<String>>,
}

/// Full live model catalog snapshot loaded from local CLI config/cache files.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct LiveModelCatalogSnapshot {
    #[serde(default)]
    pub options: Vec<LiveModelOption>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub configured_model_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub configured_display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub configured_effort: Option<String>,
    #[serde(default)]
    pub model_efforts: HashMap<String, String>,
}

// MARK: - Effort & Permission Mode Canonicalizers

pub fn normalize_effort(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim().to_lowercase();
    match trimmed.as_str() {
        "low" => Some("low".to_string()),
        "medium" | "med" => Some("medium".to_string()),
        "high" => Some("high".to_string()),
        "xhigh" | "extra_high" | "extra-high" => Some("xhigh".to_string()),
        "max" => Some("max".to_string()),
        _ => None,
    }
}

pub fn normalize_permission_mode(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim().to_lowercase();
    match trimmed.as_str() {
        "default" | "defaultmode" | "ask" | "normal" | "on-request" | "workspace-write"
        | "dontask" => Some("defaultMode".to_string()),
        "acceptedits" | "accept_edits" | "accept-edits" | "auto" | "autoedit" => {
            Some("acceptEdits".to_string())
        }
        "plan" | "planmode" | "plan_mode" | "plan-mode" => Some("plan".to_string()),
        "bypasspermissions"
        | "bypass_permissions"
        | "bypass-permissions"
        | "fullaccess"
        | "full_access"
        | "full-access"
        | "danger-full-access"
        | "never" => Some("fullAccess".to_string()),
        "readonly" | "read_only" | "read-only" => Some("readOnly".to_string()),
        _ => None,
    }
}

// MARK: - Live Transcript Signals (Claude & Codex/TraeCli)

pub fn latest_codex_signals_at(path: &Path) -> Option<TranscriptSignals> {
    let tail = read_tail_utf8(path, 128 * 1024)?;
    parse_latest_codex_signals(&tail)
}

pub fn parse_latest_codex_signals(jsonl_text: &str) -> Option<TranscriptSignals> {
    let mut signals = TranscriptSignals::default();
    let mut found_any = false;

    for raw_line in jsonl_text.lines() {
        let trimmed = raw_line.trim();
        if !trimmed.starts_with('{') {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        if val.get("type").and_then(|v| v.as_str()) != Some("turn_context") {
            continue;
        }
        let Some(payload) = val.get("payload").and_then(|v| v.as_object()) else {
            continue;
        };

        let collab = payload.get("collaboration_mode").and_then(|v| v.as_object());
        let collab_settings = collab
            .and_then(|c| c.get("settings"))
            .and_then(|v| v.as_object());

        if let Some(model) = sanitize_model_id(payload.get("model").and_then(|v| v.as_str()))
            .or_else(|| {
                sanitize_model_id(
                    collab_settings
                        .and_then(|s| s.get("model"))
                        .and_then(|v| v.as_str()),
                )
            })
        {
            signals.model_id = Some(model);
            found_any = true;
        }

        if let Some(effort) = normalize_effort(payload.get("effort").and_then(|v| v.as_str()))
            .or_else(|| {
                normalize_effort(payload.get("reasoning_effort").and_then(|v| v.as_str()))
            })
            .or_else(|| {
                normalize_effort(
                    collab_settings
                        .and_then(|s| s.get("reasoning_effort"))
                        .and_then(|v| v.as_str()),
                )
            })
        {
            signals.effort = Some(effort);
            found_any = true;
        }

        let collab_mode = collab
            .and_then(|c| c.get("mode"))
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_lowercase());
        let approval_policy = payload
            .get("approval_policy")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_lowercase());
        let sandbox_type = payload
            .get("sandbox_policy")
            .and_then(|v| {
                v.as_object()
                    .and_then(|m| m.get("type"))
                    .and_then(|t| t.as_str())
                    .or_else(|| v.as_str())
            })
            .map(|s| s.trim().to_lowercase());

        if collab_mode.as_deref() == Some("plan") {
            signals.permission_mode = Some("plan".to_string());
            found_any = true;
        } else if sandbox_type.as_deref() == Some("danger-full-access")
            || approval_policy.as_deref() == Some("never")
        {
            signals.permission_mode = Some("fullAccess".to_string());
            found_any = true;
        } else if sandbox_type.as_deref() == Some("read-only") {
            signals.permission_mode = Some("readOnly".to_string());
            found_any = true;
        } else if matches!(approval_policy.as_deref(), Some("auto") | Some("auto-review")) {
            signals.permission_mode = Some("acceptEdits".to_string());
            found_any = true;
        } else if approval_policy.is_some() || sandbox_type.is_some() {
            signals.permission_mode = Some("defaultMode".to_string());
            found_any = true;
        }
    }

    if found_any { Some(signals) } else { None }
}

pub fn latest_claude_signals_at(path: &Path) -> Option<TranscriptSignals> {
    let tail = read_tail_utf8(path, 96 * 1024)?;
    parse_latest_claude_signals(&tail)
}

pub fn parse_latest_claude_signals(jsonl_text: &str) -> Option<TranscriptSignals> {
    let mut pending_command_args: Option<String> = None;
    let mut signals = TranscriptSignals::default();
    let mut found_any = false;

    for raw_line in jsonl_text.lines() {
        let trimmed = raw_line.trim();
        if !trimmed.starts_with('{') {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let Some(obj) = val.as_object() else {
            continue;
        };

        if obj.get("type").and_then(|v| v.as_str()) == Some("permission-mode")
            && let Some(mode) =
                normalize_permission_mode(obj.get("permissionMode").and_then(|v| v.as_str()))
        {
            signals.permission_mode = Some(mode);
            found_any = true;
        }

        if let Some(message) = obj.get("message").and_then(|v| v.as_object()) {
            if let Some(model) = sanitize_model_id(message.get("model").and_then(|v| v.as_str())) {
                signals.model_id = Some(model);
                signals.display_label = None;
                pending_command_args = None;
                found_any = true;
            }
            if let Some(content) = message.get("content").and_then(|v| v.as_str())
                && inspect_claude_command_content(
                    content,
                    &mut pending_command_args,
                    &mut signals,
                )
            {
                found_any = true;
            }
        }

        if let Some(content) = obj.get("content").and_then(|v| v.as_str())
            && inspect_claude_command_content(content, &mut pending_command_args, &mut signals)
        {
            found_any = true;
        }
    }

    if found_any { Some(signals) } else { None }
}

fn inspect_claude_command_content(
    content: &str,
    pending_command_args: &mut Option<String>,
    signals: &mut TranscriptSignals,
) -> bool {
    if content.contains("<command-name>/model</command-name>") {
        *pending_command_args = extract_tag("command-args", content)
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        return false;
    }

    let Some(stdout) = extract_tag("local-command-stdout", content) else {
        return false;
    };

    if let Some(label) = extract_model_label(&stdout, "Set model to ") {
        signals.model_id = pending_command_args.take();
        signals.display_label = Some(label);
        return true;
    }
    if let Some(label) = extract_model_label(&stdout, "Kept model as ") {
        signals.model_id = None;
        signals.display_label = Some(label);
        *pending_command_args = None;
        return true;
    }
    if let Some(effort) = extract_effort_level(&stdout) {
        signals.effort = Some(effort);
        return true;
    }
    let lower_stdout = stdout.to_lowercase();
    if lower_stdout.contains("turned on plan mode") || lower_stdout.contains("entered plan mode") {
        signals.permission_mode = Some("plan".to_string());
        return true;
    }
    if lower_stdout.contains("turned off plan mode") || lower_stdout.contains("exited plan mode") {
        signals.permission_mode = Some("defaultMode".to_string());
        return true;
    }
    false
}

fn extract_effort_level(stdout: &str) -> Option<String> {
    let lower = stdout.to_lowercase();
    let needle = "set effort level to ";
    let pos = lower.find(needle)?;
    let remainder = stdout[pos + needle.len()..].trim_start();
    let token: String = remainder
        .chars()
        .take_while(|c| c.is_alphabetic() || *c == '_' || *c == '-')
        .collect();
    normalize_effort(Some(&token))
}

fn extract_tag(tag: &str, text: &str) -> Option<String> {
    let open = format!("<{tag}>");
    let close = format!("</{tag}>");
    let start = text.find(&open)? + open.len();
    let rel_end = text[start..].find(&close)?;
    Some(text[start..start + rel_end].to_string())
}

fn extract_model_label(stdout: &str, prefix: &str) -> Option<String> {
    let lower = stdout.to_lowercase();
    let pos = lower.find(&prefix.to_lowercase())?;
    let remainder = stdout[pos + prefix.len()..].trim_start();
    let mut raw_label = if let Some(after_tick) = remainder.strip_prefix('`') {
        if let Some(end_tick) = after_tick.find('`') {
            after_tick[..end_tick].to_string()
        } else {
            remainder.to_string()
        }
    } else {
        let cut = remainder
            .split(" and saved")
            .next()
            .unwrap_or(remainder);
        cut.split(" for this session")
            .next()
            .unwrap_or(cut)
            .trim()
            .to_string()
    };
    if let Some(stripped) = raw_label.strip_suffix(" (default)") {
        raw_label = stripped.to_string();
    }
    let cleaned = raw_label.trim();
    if cleaned.is_empty() {
        None
    } else {
        Some(cleaned.to_string())
    }
}

fn sanitize_model_id(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    if trimmed.is_empty() || trimmed == "<synthetic>" {
        None
    } else {
        Some(trimmed.to_string())
    }
}

// MARK: - Codex / TraeCli Streaming First-Line `cwd` Scanner

/// Streaming JSON scanner that extracts `payload.cwd` (or legacy top-level `cwd`)
/// from the first line of a Codex/TraeCli rollout without parsing multi-MB
/// `base_instructions` strings.
pub fn extract_codex_first_line_cwd(path: &Path) -> Option<String> {
    let mut file = File::open(path).ok()?;
    let chunk_size = 4096usize;
    let max_bytes = 16 * 1024 * 1024usize;
    let mut buf = vec![0u8; chunk_size];
    let mut scanner = SessionMetadataCwdScanner::default();
    let mut total_read = 0usize;

    while total_read < max_bytes && !scanner.is_finished() {
        let to_read = chunk_size.min(max_bytes - total_read);
        let n = file.read(&mut buf[..to_read]).ok()?;
        if n == 0 {
            break;
        }
        total_read += n;
        if let Some(cwd) = scanner.consume(&buf[..n]) {
            return Some(cwd);
        }
    }
    None
}

/// Scans an in-memory first-line buffer for `payload.cwd` or top-level `cwd`.
pub fn scan_codex_first_line_cwd_bytes(bytes: &[u8]) -> Option<String> {
    let mut scanner = SessionMetadataCwdScanner::default();
    scanner.consume(bytes)
}

#[derive(Default)]
pub struct SessionMetadataCwdScanner {
    depth: usize,
    in_string: bool,
    escaped: bool,
    capture_key: bool,
    key_buf: Vec<u8>,
    expect_colon_depth: Option<usize>,
    expect_value_for_key: Option<(usize, String)>,
    payload_depth: Option<usize>,
    capturing_cwd_value: bool,
    cwd_raw: Vec<u8>,
    finished: bool,
}

impl SessionMetadataCwdScanner {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn is_finished(&self) -> bool {
        self.finished
    }

    pub fn consume(&mut self, chunk: &[u8]) -> Option<String> {
        for &b in chunk {
            if self.finished {
                return None;
            }
            if b == b'\n' {
                self.finished = true;
                return None;
            }

            if self.capturing_cwd_value {
                if self.escaped {
                    self.cwd_raw.push(b);
                    self.escaped = false;
                } else if b == b'\\' {
                    self.cwd_raw.push(b);
                    self.escaped = true;
                } else if b == b'"' {
                    self.capturing_cwd_value = false;
                    self.in_string = false;
                    let mut quoted = Vec::with_capacity(self.cwd_raw.len() + 2);
                    quoted.push(b'"');
                    quoted.extend_from_slice(&self.cwd_raw);
                    quoted.push(b'"');
                    self.cwd_raw.clear();
                    if let Ok(decoded) = serde_json::from_slice::<String>(&quoted) {
                        let trimmed = decoded.trim();
                        if !trimmed.is_empty() {
                            self.finished = true;
                            return Some(trimmed.to_string());
                        }
                    }
                    self.expect_value_for_key = None;
                } else {
                    self.cwd_raw.push(b);
                }
                continue;
            }

            if self.in_string {
                if self.escaped {
                    if self.capture_key && self.key_buf.len() < 64 {
                        self.key_buf.push(b);
                    }
                    self.escaped = false;
                } else if b == b'\\' {
                    if self.capture_key && self.key_buf.len() < 64 {
                        self.key_buf.push(b);
                    }
                    self.escaped = true;
                } else if b == b'"' {
                    self.in_string = false;
                    if self.capture_key {
                        self.capture_key = false;
                        self.expect_colon_depth = Some(self.depth);
                    }
                } else if self.capture_key && self.key_buf.len() < 64 {
                    self.key_buf.push(b);
                }
                continue;
            }

            match b {
                b' ' | b'\t' | b'\r' => {}
                b'{' => {
                    if let Some((kdepth, ref key)) = self.expect_value_for_key {
                        if kdepth == 1 && key == "payload" {
                            self.payload_depth = Some(2);
                        }
                    }
                    self.expect_value_for_key = None;
                    self.expect_colon_depth = None;
                    self.depth += 1;
                }
                b'}' => {
                    if self.payload_depth == Some(self.depth) {
                        self.payload_depth = None;
                    }
                    self.depth = self.depth.saturating_sub(1);
                    self.expect_value_for_key = None;
                    self.expect_colon_depth = None;
                    if self.depth == 0 {
                        self.finished = true;
                    }
                }
                b':' => {
                    if self.expect_colon_depth == Some(self.depth) {
                        let key = String::from_utf8_lossy(&self.key_buf).into_owned();
                        self.key_buf.clear();
                        self.expect_colon_depth = None;
                        self.expect_value_for_key = Some((self.depth, key));
                    }
                }
                b',' => {
                    self.expect_value_for_key = None;
                    self.expect_colon_depth = None;
                }
                b'"' => {
                    if let Some((kdepth, ref key)) = self.expect_value_for_key {
                        let is_cwd = key == "cwd"
                            && (kdepth == 1 || self.payload_depth == Some(kdepth));
                        if is_cwd {
                            self.in_string = true;
                            self.capturing_cwd_value = true;
                            self.cwd_raw.clear();
                            self.expect_value_for_key = None;
                            continue;
                        }
                        // Non-cwd string value: skip without capturing key.
                        self.in_string = true;
                        self.capture_key = false;
                        self.expect_value_for_key = None;
                    } else {
                        // Start of an object key at depth 1 or inside `payload` (depth 2).
                        self.in_string = true;
                        let interesting_depth =
                            self.depth == 1 || self.payload_depth == Some(self.depth);
                        self.capture_key = interesting_depth;
                        self.key_buf.clear();
                    }
                }
                _ => {
                    // Non-object / non-string scalar value (number, bool, null, `[`)
                    if self.expect_value_for_key.is_some() {
                        self.expect_value_for_key = None;
                    }
                }
            }
        }
        None
    }
}

// MARK: - Cheap Transcript Titles

pub fn extract_transcript_title(agent_id: &str, path: &Path) -> Option<String> {
    let lower = agent_id.trim().to_lowercase();
    match lower.as_str() {
        "claude" | "claude-code" => claude_title(path),
        "codex" | "traecli" | "trae-cli" | "trae" | "traex" => codex_title(path),
        "cursor" | "cursor-cli" | "cursor-agent" => cursor_title(path),
        "gemini" => gemini_title(path),
        "agy" | "google-antigravity" | "antigravity-cli" => agy_title(path),
        _ => None,
    }
}

pub fn titleize(raw: &str) -> String {
    let cleaned = raw
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    let mut collapsed = String::with_capacity(cleaned.len().min(120));
    let mut last_ws = false;
    for ch in cleaned.chars() {
        if ch.is_whitespace() {
            if !last_ws && !collapsed.is_empty() {
                collapsed.push(' ');
                last_ws = true;
            }
        } else {
            collapsed.push(ch);
            last_ws = false;
        }
        if collapsed.chars().count() >= 100 {
            break;
        }
    }
    let trimmed = collapsed.trim();
    if trimmed.chars().count() > 80 {
        let mut s: String = trimmed.chars().take(79).collect();
        s.push('…');
        s
    } else {
        trimmed.to_string()
    }
}

fn read_prefix_utf8(path: &Path, max_bytes: usize) -> Option<String> {
    let mut file = File::open(path).ok()?;
    let mut buf = Vec::new();
    file.by_ref().take(max_bytes as u64).read_to_end(&mut buf).ok()?;
    if buf.is_empty() {
        return None;
    }
    Some(String::from_utf8_lossy(&buf).into_owned())
}

fn claude_title(path: &Path) -> Option<String> {
    let text = read_prefix_utf8(path, 256 * 1024)?;
    let include_sidechain = is_claude_subagent_transcript_path(path);
    let mut summary: Option<String> = None;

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
        let entry_type = obj.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if summary.is_none()
            && entry_type == "summary"
            && let Some(s) = obj
                .get("summary")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
        {
            summary = Some(s.to_string());
        }
        if entry_type != "user" {
            continue;
        }
        if obj.get("isMeta").and_then(|v| v.as_bool()) == Some(true) {
            continue;
        }
        if !include_sidechain && obj.get("isSidechain").and_then(|v| v.as_bool()) == Some(true) {
            continue;
        }
        let provenance = user_prompt_provenance(&val);
        if provenance == PromptProvenance::NonHuman && !include_sidechain {
            continue;
        }
        let message = obj.get("message").and_then(|v| v.as_object()).unwrap_or(obj);
        let Some(content) = message.get("content") else {
            continue;
        };
        let visible = claude_visible_prompt_text(content, provenance == PromptProvenance::Human);
        if !visible.is_empty() {
            return Some(titleize(&visible));
        }
    }
    summary.map(|s| titleize(&s))
}

/// Maximum bytes scanned from the start of a Codex / TraeCli rollout when
/// extracting the first user prompt title. Modern rollouts can place 250–350 KiB
/// of system metadata, tool schemas, AGENTS.md, and `world_state` ahead of the
/// first user message, so we stream line-by-line up to this bounded cap and stop
/// as soon as the first real user turn is found.
const CODEX_TITLE_MAX_SCAN_BYTES: usize = 2 * 1024 * 1024;
/// After locating a fallback `response_item` user message, scan at most this
/// many additional lines for a paired `event_msg` (`user_message` /
/// `item_completed`) before returning the candidate.
const CODEX_TITLE_POST_CANDIDATE_LINES: usize = 16;

fn codex_title(path: &Path) -> Option<String> {
    let file = File::open(path).ok()?;
    let mut reader = BufReader::with_capacity(32 * 1024, file);
    let mut line_buf = Vec::new();
    let mut bytes_scanned: usize = 0;
    let mut response_candidate: Option<String> = None;
    let mut lines_after_candidate: usize = 0;

    while bytes_scanned < CODEX_TITLE_MAX_SCAN_BYTES {
        line_buf.clear();
        let Ok(n) = reader.read_until(b'\n', &mut line_buf) else {
            break;
        };
        if n == 0 {
            break;
        }
        bytes_scanned = bytes_scanned.saturating_add(n);
        if response_candidate.is_some() {
            lines_after_candidate += 1;
            if lines_after_candidate > CODEX_TITLE_POST_CANDIDATE_LINES {
                break;
            }
        }

        let line = String::from_utf8_lossy(&line_buf);
        let line_trimmed = line.trim();
        if line_trimmed.is_empty() {
            continue;
        }
        // Fast pre-filter: skip large non-user lines (session_meta, world_state,
        // developer instructions, tool outputs) without paying serde_json cost.
        let maybe_relevant_type = line_trimmed.contains("\"history_mutation\"")
            || line_trimmed.contains("\"event_msg\"")
            || line_trimmed.contains("\"response_item\"");
        if !maybe_relevant_type {
            continue;
        }
        let maybe_user_marker = line_trimmed.contains("\"user\"")
            || line_trimmed.contains("\"user_message\"")
            || line_trimmed.contains("\"UserMessage\"");
        if !maybe_user_marker {
            continue;
        }

        let Ok(val) = serde_json::from_str::<Value>(line_trimmed) else {
            continue;
        };
        let Some(obj) = val.as_object() else {
            continue;
        };
        let entry_type = obj.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let Some(payload) = obj.get("payload").and_then(|v| v.as_object()) else {
            continue;
        };

        if entry_type == "history_mutation" {
            if let Some(completions) = payload.get("display_completions").and_then(|v| v.as_array())
            {
                for entry in completions {
                    if let Some(item) = entry.get("item").and_then(|v| v.as_object())
                        && item.get("type").and_then(|v| v.as_str()) == Some("UserMessage")
                        && let Some(msg) = codex_blocks_text(item.get("content"))
                    {
                        let trimmed = msg.trim();
                        if !trimmed.is_empty() && !is_codex_injected_context(trimmed) {
                            return Some(titleize(trimmed));
                        }
                    }
                }
            }
            if let Some(items) = payload.get("items").and_then(|v| v.as_array()) {
                for item in items {
                    if item.get("type").and_then(|v| v.as_str()) == Some("message")
                        && item.get("role").and_then(|v| v.as_str()) == Some("user")
                        && let Some(msg) = codex_blocks_text(item.get("content"))
                    {
                        let trimmed = msg.trim();
                        if !trimmed.is_empty() && !is_codex_injected_context(trimmed) {
                            return Some(titleize(trimmed));
                        }
                    }
                }
            }
        }

        if entry_type == "event_msg" {
            let ev_type = payload.get("type").and_then(|v| v.as_str()).unwrap_or("");
            if ev_type == "user_message"
                && let Some(msg) = payload
                    .get("message")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty() && !is_codex_injected_context(s))
            {
                return Some(titleize(msg));
            }
            if ev_type == "item_completed"
                && let Some(item) = payload.get("item").and_then(|v| v.as_object())
                && item.get("type").and_then(|v| v.as_str()) == Some("UserMessage")
                && let Some(msg) = codex_blocks_text(item.get("content"))
            {
                let trimmed = msg.trim();
                if !trimmed.is_empty() && !is_codex_injected_context(trimmed) {
                    return Some(titleize(trimmed));
                }
            }
        }

        if response_candidate.is_none()
            && entry_type == "response_item"
            && payload.get("type").and_then(|v| v.as_str()) == Some("message")
            && payload.get("role").and_then(|v| v.as_str()) == Some("user")
            && let Some(msg) = codex_blocks_text(payload.get("content"))
        {
            let trimmed = msg.trim();
            if !trimmed.is_empty() && !is_codex_injected_context(trimmed) {
                response_candidate = Some(trimmed.to_string());
                lines_after_candidate = 0;
            }
        }
    }
    response_candidate.map(|s| titleize(&s))
}

fn codex_blocks_text(content: Option<&Value>) -> Option<String> {
    let val = content?;
    if let Some(s) = val.as_str() {
        return Some(s.to_string());
    }
    if let Some(arr) = val.as_array() {
        let mut parts = Vec::new();
        for item in arr {
            if let Some(text) = item
                .get("text")
                .or_else(|| item.get("input_text"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                parts.push(text);
            }
        }
        if !parts.is_empty() {
            return Some(parts.join("\n"));
        }
    }
    None
}

pub(crate) fn is_codex_injected_context(text: &str) -> bool {
    let trimmed = text.trim();
    trimmed.starts_with("<environment_context>")
        || trimmed.starts_with("<INSTRUCTIONS>")
        || trimmed.starts_with("<permissions instructions>")
        || trimmed.starts_with("<collaboration_mode>")
        || trimmed.starts_with("<user_instructions>")
        || trimmed.starts_with("<turn_aborted>")
        || trimmed.starts_with("<subagent_notification>")
        || trimmed.starts_with("<task-notification>")
        || trimmed.starts_with("<system-reminder>")
        || trimmed.starts_with("<teammate-message")
        || trimmed.starts_with("<skill>")
        || trimmed.starts_with("# AGENTS.md")
}

fn cursor_title(path: &Path) -> Option<String> {
    let text = read_prefix_utf8(path, 256 * 1024)?;
    for line in text.split('\n') {
        if line.is_empty() {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if val.get("role").and_then(|v| v.as_str()) != Some("user") {
            continue;
        }
        let Some(content) = val.get("message").and_then(|m| m.get("content")) else {
            continue;
        };
        let raw = match content {
            Value::String(s) => Some(s.clone()),
            Value::Array(blocks) => blocks.iter().find_map(|b| {
                if b.get("type").and_then(|v| v.as_str()) == Some("text") {
                    b.get("text").and_then(|v| v.as_str()).map(str::to_string)
                } else {
                    None
                }
            }),
            _ => None,
        };
        if let Some(raw_text) = raw {
            let cleaned = strip_prompt_wrappers(&raw_text);
            if !cleaned.is_empty() {
                return Some(titleize(&cleaned));
            }
        }
    }
    None
}

fn gemini_title(path: &Path) -> Option<String> {
    let data = std::fs::read(path).ok()?;
    let val: Value = serde_json::from_slice(&data).ok()?;
    let messages = val.get("messages")?.as_array()?;
    for msg in messages {
        if msg
            .get("type")
            .and_then(|v| v.as_str())
            .map(|s| s.eq_ignore_ascii_case("user"))
            != Some(true)
        {
            continue;
        }
        let text = match msg.get("content") {
            Some(Value::String(s)) => Some(s.clone()),
            Some(Value::Array(parts)) => {
                let joined: Vec<&str> = parts
                    .iter()
                    .filter_map(|p| p.get("text").and_then(|v| v.as_str()))
                    .collect();
                if joined.is_empty() {
                    None
                } else {
                    Some(joined.join("\n"))
                }
            }
            _ => None,
        };
        if let Some(t) = text.filter(|s| !s.trim().is_empty()) {
            return Some(titleize(&t));
        }
    }
    None
}

fn agy_title(path: &Path) -> Option<String> {
    let file = File::open(path).ok()?;
    let reader = BufReader::new(file);
    for line_res in reader.lines() {
        let Ok(line) = line_res else { continue };
        if line.is_empty() {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if val.get("type").and_then(|v| v.as_str()) == Some("USER_INPUT")
            && let Some(raw) = val.get("content").and_then(|v| v.as_str())
        {
            let cleaned = strip_prompt_wrappers(raw);
            if !cleaned.is_empty() {
                return Some(titleize(&cleaned));
            }
        }
    }
    None
}

// MARK: - Live Model Catalog Loader

pub fn load_live_model_catalog(
    agent_id: &str,
    working_directory: Option<&str>,
    home_directory: &Path,
) -> LiveModelCatalogSnapshot {
    let normalized = agent_id.trim().to_lowercase();
    match normalized.as_str() {
        "claude" | "claude-code" => load_claude_catalog(working_directory, home_directory),
        "codex" => load_codex_catalog(home_directory),
        "traecli" | "traex" | "trae-cli" => load_traecli_catalog(home_directory),
        "cursor" | "cursor-cli" | "cursor-agent" => load_cursor_catalog(home_directory),
        "agy" | "google-antigravity" | "antigravity-cli" => load_agy_catalog(home_directory),
        "gemini" => load_gemini_catalog(home_directory),
        "opencode" | "open-code" => load_opencode_catalog(working_directory, home_directory),
        _ => LiveModelCatalogSnapshot::default(),
    }
}

pub fn format_claude_model_display_name(raw_id: &str) -> String {
    let trimmed = raw_id.trim();
    if trimmed.is_empty() {
        return raw_id.to_string();
    }
    let has_1m = trimmed.to_lowercase().ends_with("[1m]");
    let base = if has_1m {
        &trimmed[..trimmed.len() - 4]
    } else {
        trimmed
    };
    let lower = base.to_lowercase();
    if let Some(rest) = lower.strip_prefix("claude-") {
        let parts: Vec<&str> = rest.split('-').collect();
        if let Some(&family) = parts.first()
            && matches!(family, "opus" | "fable" | "sonnet" | "haiku")
        {
            let numeric: Vec<&str> = parts[1..]
                .iter()
                .copied()
                .take_while(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()) && p.len() <= 2)
                .collect();
            let mut family_chars = family.chars();
            let family_name = match family_chars.next() {
                Some(first) => format!("{}{}", first.to_uppercase(), family_chars.as_str()),
                None => String::new(),
            };
            let version = if numeric.is_empty() {
                String::new()
            } else {
                format!(" {}", numeric.join("."))
            };
            let suffix = if has_1m { " (1M)" } else { "" };
            return format!("{family_name}{version}{suffix}");
        }
    }
    trimmed.to_string()
}

pub fn static_presets(agent_id: &str) -> Vec<LiveModelOption> {
    let opt = |id: &str, name: &str| LiveModelOption {
        id: id.to_string(),
        display_name: name.to_string(),
        subtitle: id.to_string(),
        group: "primary".to_string(),
        supported_efforts: None,
    };
    let opt_with_efforts = |id: &str, name: &str, efforts: &[&str]| LiveModelOption {
        id: id.to_string(),
        display_name: name.to_string(),
        subtitle: id.to_string(),
        group: "primary".to_string(),
        supported_efforts: Some(efforts.iter().map(|s| (*s).to_string()).collect()),
    };
    match agent_id.trim().to_lowercase().as_str() {
        "claude" => vec![
            opt("default", "Default"),
            opt("opus", "Opus"),
            opt("fable", "Fable"),
            opt("sonnet", "Sonnet"),
            opt("haiku", "Haiku"),
            opt("opus[1m]", "Opus (1M)"),
            opt("sonnet[1m]", "Sonnet (1M)"),
        ],
        "codex" => vec![
            opt("gpt-5.4", "GPT-5.4"),
            opt("gpt-5.3-codex", "GPT-5.3 Codex"),
            opt("gpt-5.2-codex", "GPT-5.2 Codex"),
            opt("gpt-5-mini", "GPT-5 Mini"),
            opt("o3", "o3"),
        ],
        "cursor" | "cursor-cli" => vec![
            opt("auto", "Auto"),
            opt("composer-2.5", "Composer 2.5"),
            opt("claude-sonnet-5-thinking", "Claude Sonnet 5 Thinking"),
            opt("claude-opus-5-thinking", "Claude Opus 5 Thinking"),
            opt("gpt-5.2", "GPT-5.2"),
        ],
        "traecli" | "traex" => vec![
            opt("Seed-2.1-Pro", "Seed 2.1 Pro"),
            opt("Seed-2.1-Turbo", "Seed 2.1 Turbo"),
            opt("GPT-5.6-Sol", "GPT-5.6 Sol"),
            opt("DeepSeek-V4-Pro", "DeepSeek V4 Pro"),
            opt("Gemini-3.1-Pro-Preview", "Gemini 3.1 Pro"),
        ],
        "gemini" => vec![
            opt("gemini-2.5-pro", "Gemini 2.5 Pro"),
            opt("gemini-2.5-flash", "Gemini 2.5 Flash"),
        ],
        "agy" | "google-antigravity" | "antigravity-cli" => vec![
            opt_with_efforts(
                "gemini-4-neon",
                "Gemini 4 Neon",
                &["low", "medium", "high", "xhigh"],
            ),
            opt_with_efforts(
                "gemini-4-carbon",
                "Gemini 4 Carbon",
                &["low", "medium", "high"],
            ),
            opt_with_efforts(
                "gemini-helium",
                "Gemini Helium",
                &["low", "medium", "high", "xhigh"],
            ),
            opt_with_efforts(
                "gemini-4-hydrogen",
                "Gemini 4 Hydrogen",
                &["low", "medium", "high", "xhigh"],
            ),
            opt_with_efforts(
                "claude-opus-5-5",
                "Claude Opus 5.5",
                &["low", "medium", "high"],
            ),
            opt_with_efforts(
                "claude-sonnet-5-5",
                "Claude Sonnet 5.5",
                &["low", "medium", "high"],
            ),
            opt_with_efforts("gemini-pro-orchestrator-neon", "Orchestrator (Neon)", &[]),
            opt_with_efforts("gemini-pro-orchestrator", "Orchestrator (Carbon)", &[]),
        ],
        _ => Vec::new(),
    }
}

/// Splits an Antigravity (`agy`) effort-suffixed model ID or settings display name
/// (such as `"gemini-4-neon-xhigh"` or `"Gemini Neon (XHigh)"`) into its canonical
/// base model ID and extracted reasoning effort level.
pub fn split_agy_model_and_effort(raw: &str) -> (String, Option<String>) {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return (String::new(), None);
    }

    // Parse display-style names saved by `agy` in settings.json, e.g. "Gemini Neon (XHigh)".
    let lower = trimmed.to_lowercase();
    if lower == "orchestrator (neon)" || lower == "gemini-pro-orchestrator-neon" {
        return ("gemini-pro-orchestrator-neon".to_string(), None);
    }
    if lower == "orchestrator (carbon)" || lower == "gemini-pro-orchestrator" {
        return ("gemini-pro-orchestrator".to_string(), None);
    }

    let (base_candidate, paren_effort) = if let Some(open) = trimmed.rfind('(')
        && trimmed.ends_with(')')
    {
        let inner = trimmed[open + 1..trimmed.len() - 1].trim();
        if let Some(eff) = normalize_effort(Some(inner)) {
            (trimmed[..open].trim(), Some(eff))
        } else {
            (trimmed, None)
        }
    } else {
        (trimmed, None)
    };

    let base_lower = base_candidate.to_lowercase();
    let display_alias = match base_lower.as_str() {
        "gemini neon" | "gemini 4 neon" => Some("gemini-4-neon"),
        "gemini carbon" | "gemini 4 carbon" => Some("gemini-4-carbon"),
        "gemini helium" => Some("gemini-helium"),
        "gemini hydrogen" | "gemini 4 hydrogen" => Some("gemini-4-hydrogen"),
        "claude opus 5.5" => Some("claude-opus-5-5"),
        "claude sonnet 5.5" => Some("claude-sonnet-5-5"),
        _ => None,
    };
    if let Some(canonical) = display_alias {
        return (canonical.to_string(), paren_effort);
    }

    const AGY_BASE_PREFIXES: &[&str] = &[
        "gemini-4-neon",
        "gemini-4-carbon",
        "gemini-helium",
        "gemini-4-hydrogen",
        "claude-opus-5-5",
        "claude-sonnet-5-5",
    ];
    for base in AGY_BASE_PREFIXES {
        if base_lower == *base {
            return ((*base).to_string(), paren_effort);
        }
        if let Some(suffix) = base_lower.strip_prefix(&format!("{base}-"))
            && let Some(eff) = normalize_effort(Some(suffix))
        {
            return ((*base).to_string(), paren_effort.or(Some(eff)));
        }
    }

    (base_candidate.to_string(), paren_effort)
}

fn load_gemini_catalog(home: &Path) -> LiveModelCatalogSnapshot {
    let settings = home.join(".gemini/settings.json");
    let configured = read_json_object(&settings).and_then(|json| {
        if let Some(model_obj) = json.get("model").and_then(|v| v.as_object()) {
            non_empty_json_str(model_obj.get("name"))
                .or_else(|| non_empty_json_str(model_obj.get("id")))
        } else {
            non_empty_json_str(json.get("model"))
        }
    });
    let mut options = static_presets("gemini");
    if let Some(ref model) = configured
        && !options.iter().any(|o| o.id.eq_ignore_ascii_case(model))
    {
        options.insert(
            0,
            LiveModelOption {
                id: model.clone(),
                display_name: model.clone(),
                subtitle: model.clone(),
                group: "primary".to_string(),
                supported_efforts: None,
            },
        );
    }
    LiveModelCatalogSnapshot {
        options,
        configured_model_id: configured,
        ..Default::default()
    }
}

fn load_opencode_catalog(working_dir: Option<&str>, home: &Path) -> LiveModelCatalogSnapshot {
    let mut config_paths = vec![home.join(".config/opencode/opencode.json")];
    if let Some(wd) = working_dir.filter(|s| !s.is_empty()) {
        config_paths.push(PathBuf::from(wd).join("opencode.json"));
    }
    let mut configured_model: Option<String> = None;
    let mut options = Vec::new();
    let mut seen = HashSet::new();
    let mut append = |opt: LiveModelOption| {
        if seen.insert(opt.id.to_lowercase()) {
            options.push(opt);
        }
    };

    for path in config_paths {
        let Some(json) = read_json_object(&path) else {
            continue;
        };
        if let Some(model) = non_empty_json_str(json.get("model")) {
            configured_model = Some(model.clone());
            append(LiveModelOption {
                id: model.clone(),
                display_name: model.clone(),
                subtitle: model,
                group: "primary".to_string(),
                supported_efforts: None,
            });
        }
        if let Some(small) = non_empty_json_str(json.get("small_model")) {
            append(LiveModelOption {
                id: small.clone(),
                display_name: small.clone(),
                subtitle: small,
                group: "primary".to_string(),
                supported_efforts: None,
            });
        }
        if let Some(providers) = json.get("provider").and_then(|v| v.as_object()) {
            let mut provider_ids: Vec<&String> = providers.keys().collect();
            provider_ids.sort();
            for pid in provider_ids {
                let Some(models) = providers
                    .get(pid)
                    .and_then(|p| p.get("models"))
                    .and_then(|m| m.as_object())
                else {
                    continue;
                };
                let mut model_keys: Vec<&String> = models.keys().collect();
                model_keys.sort();
                for mk in model_keys {
                    let trimmed = mk.trim();
                    if trimmed.is_empty() {
                        continue;
                    }
                    let full_id = if trimmed.contains('/') {
                        trimmed.to_string()
                    } else {
                        format!("{pid}/{trimmed}")
                    };
                    let display = models
                        .get(mk)
                        .and_then(|v| v.as_object())
                        .and_then(|m| non_empty_json_str(m.get("name")))
                        .unwrap_or_else(|| full_id.clone());
                    let is_configured = configured_model
                        .as_deref()
                        .is_some_and(|c| c.eq_ignore_ascii_case(&full_id));
                    append(LiveModelOption {
                        id: full_id.clone(),
                        display_name: display,
                        subtitle: full_id,
                        group: if is_configured { "primary" } else { "gateway" }.to_string(),
                        supported_efforts: None,
                    });
                }
            }
        }
    }

    LiveModelCatalogSnapshot {
        options,
        configured_model_id: configured_model,
        ..Default::default()
    }
}

fn load_agy_catalog(home: &Path) -> LiveModelCatalogSnapshot {
    let settings = home.join(".gemini/antigravity-cli/settings.json");
    let raw_configured = read_json_object(&settings).and_then(|json| {
        non_empty_json_str(json.get("model"))
            .or_else(|| non_empty_json_str(json.get("defaultModel")))
    });
    let explicit_effort = read_json_object(&settings)
        .and_then(|json| normalize_effort(json.get("effort").and_then(|v| v.as_str())));

    let mut options = static_presets("agy");
    let mut configured_model_id: Option<String> = None;
    let mut configured_display_name: Option<String> = None;
    let mut configured_effort = explicit_effort;

    if let Some(ref raw_model) = raw_configured {
        let (base_id, parsed_effort) = split_agy_model_and_effort(raw_model);
        if configured_effort.is_none() {
            configured_effort = parsed_effort;
        }
        if !base_id.is_empty() {
            if let Some(matched) = options.iter().find(|o| o.id.eq_ignore_ascii_case(&base_id)) {
                configured_model_id = Some(matched.id.clone());
                configured_display_name = Some(matched.display_name.clone());
            } else {
                configured_model_id = Some(base_id.clone());
                configured_display_name = Some(base_id.clone());
                options.insert(
                    0,
                    LiveModelOption {
                        id: base_id.clone(),
                        display_name: base_id.clone(),
                        subtitle: base_id,
                        group: "primary".to_string(),
                        supported_efforts: None,
                    },
                );
            }
        }
    }

    LiveModelCatalogSnapshot {
        options,
        configured_model_id,
        configured_display_name,
        configured_effort,
        model_efforts: HashMap::new(),
    }
}

fn load_claude_catalog(working_dir: Option<&str>, home: &Path) -> LiveModelCatalogSnapshot {
    let claude_dir = home.join(".claude");
    let mut settings_paths = vec![claude_dir.join("settings.json")];
    if let Some(wd) = working_dir.filter(|s| !s.is_empty()) {
        let project_claude = PathBuf::from(wd).join(".claude");
        settings_paths.push(project_claude.join("settings.json"));
        settings_paths.push(project_claude.join("settings.local.json"));
    }

    let mut configured_model: Option<String> = None;
    let mut top_level_effort: Option<String> = None;
    let mut model_efforts: HashMap<String, String> = HashMap::new();
    let mut configured_model_ids: Vec<String> = Vec::new();
    let mut gateway_enabled = true;

    for path in settings_paths {
        let Some(json) = read_json_object(&path) else {
            continue;
        };
        if let Some(model) = non_empty_json_str(json.get("model")) {
            configured_model = Some(model.clone());
            configured_model_ids.push(model);
        }
        if let Some(effort) =
            normalize_effort(json.get("effortLevel").and_then(|v| v.as_str()))
        {
            top_level_effort = Some(effort);
        }
        if let Some(settings_map) = json.get("modelSettings").and_then(|v| v.as_object()) {
            let mut keys: Vec<&String> = settings_map.keys().collect();
            keys.sort();
            for key in keys {
                let trimmed = key.trim();
                if trimmed.is_empty() {
                    continue;
                }
                configured_model_ids.push(trimmed.to_string());
                if let Some(effort) = settings_map
                    .get(key)
                    .and_then(|v| v.get("effortLevel"))
                    .and_then(|v| v.as_str())
                    .and_then(|s| normalize_effort(Some(s)))
                {
                    model_efforts.insert(trimmed.to_lowercase(), effort);
                }
            }
        }
        if let Some(env) = json.get("env").and_then(|v| v.as_object()) {
            if let Some(discovery) = env
                .get("CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY")
                .and_then(|v| v.as_str())
                && (discovery == "0" || discovery.eq_ignore_ascii_case("false"))
            {
                gateway_enabled = false;
            }
            for key in [
                "ANTHROPIC_MODEL",
                "ANTHROPIC_DEFAULT_OPUS_MODEL",
                "ANTHROPIC_DEFAULT_SONNET_MODEL",
                "ANTHROPIC_DEFAULT_HAIKU_MODEL",
            ] {
                if let Some(env_model) = non_empty_json_str(env.get(key)) {
                    configured_model_ids.push(env_model.clone());
                    if key == "ANTHROPIC_MODEL" && configured_model.is_none() {
                        configured_model = Some(env_model);
                    }
                }
            }
        }
    }

    let mut options = Vec::new();
    let mut seen = HashSet::new();
    let mut append = |opt: LiveModelOption| {
        if seen.insert(opt.id.to_lowercase()) {
            options.push(opt);
        }
    };

    append(LiveModelOption {
        id: "default".to_string(),
        display_name: "Default".to_string(),
        subtitle: "default".to_string(),
        group: "primary".to_string(),
        supported_efforts: None,
    });

    for model_id in &configured_model_ids {
        if is_likely_claude_native_model(model_id) {
            append(LiveModelOption {
                id: model_id.clone(),
                display_name: format_claude_model_display_name(model_id),
                subtitle: model_id.clone(),
                group: "primary".to_string(),
                supported_efforts: None,
            });
        }
    }

    if let Some(root_json) = read_json_object(&home.join(".claude.json"))
        && let Some(extra) = root_json
            .get("additionalModelOptionsCache")
            .and_then(|v| v.as_array())
    {
        for entry in extra {
            if entry.get("disabled").and_then(|v| v.as_bool()) == Some(true) {
                continue;
            }
            let Some(value) = non_empty_json_str(entry.get("value")) else {
                continue;
            };
            let label = non_empty_json_str(entry.get("label"))
                .unwrap_or_else(|| format_claude_model_display_name(&value));
            append(LiveModelOption {
                id: value.clone(),
                display_name: label,
                subtitle: value,
                group: "primary".to_string(),
                supported_efforts: None,
            });
        }
    }

    for (id, name) in [
        ("opus", "Opus"),
        ("fable", "Fable"),
        ("sonnet", "Sonnet"),
        ("haiku", "Haiku"),
        ("opus[1m]", "Opus (1M)"),
        ("sonnet[1m]", "Sonnet (1M)"),
    ] {
        append(LiveModelOption {
            id: id.to_string(),
            display_name: name.to_string(),
            subtitle: id.to_string(),
            group: "primary".to_string(),
            supported_efforts: None,
        });
    }

    if gateway_enabled
        && let Some(gw) = read_json_object(&claude_dir.join("cache/gateway-models.json"))
        && let Some(models) = gw.get("models").and_then(|v| v.as_array())
    {
        for item in models {
            let Some(id) = non_empty_json_str(item.get("id")) else {
                continue;
            };
            let display = non_empty_json_str(item.get("display_name"))
                .unwrap_or_else(|| format_claude_model_display_name(&id));
            append(LiveModelOption {
                id: id.clone(),
                display_name: display,
                subtitle: id,
                group: "gateway".to_string(),
                supported_efforts: None,
            });
        }
    }

    if let Some(ref model) = configured_model {
        append(LiveModelOption {
            id: model.clone(),
            display_name: format_claude_model_display_name(model),
            subtitle: model.clone(),
            group: "primary".to_string(),
            supported_efforts: None,
        });
    }

    let resolved_effort = configured_model
        .as_ref()
        .and_then(|m| model_efforts.get(&m.to_lowercase()).cloned())
        .or(top_level_effort);

    LiveModelCatalogSnapshot {
        options,
        configured_model_id: configured_model,
        configured_display_name: None,
        configured_effort: resolved_effort,
        model_efforts,
    }
}

fn load_codex_catalog(home: &Path) -> LiveModelCatalogSnapshot {
    let codex_dir = resolve_home_override(home, ".codex", "CODEX_HOME");
    load_codex_style_catalog(
        &codex_dir.join("config.toml"),
        &[codex_dir.join("models_cache.json")],
        static_presets("codex"),
    )
}

fn load_traecli_catalog(home: &Path) -> LiveModelCatalogSnapshot {
    let trae_dir = resolve_home_override(home, ".trae", "TRAE_HOME");
    load_codex_style_catalog(
        &trae_dir.join("traecli.toml"),
        &[
            trae_dir.join("cli/models_cache.json"),
            trae_dir.join("models_cache.json"),
        ],
        static_presets("traecli"),
    )
}

fn load_cursor_catalog(home: &Path) -> LiveModelCatalogSnapshot {
    let config_path = home.join(".cursor/cli-config.json");
    let Some(json) = read_json_object(&config_path) else {
        return LiveModelCatalogSnapshot::default();
    };
    let model_obj = json.get("model").and_then(|v| v.as_object());
    let selected_obj = json.get("selectedModel").and_then(|v| v.as_object());

    let configured_id = selected_obj
        .and_then(|m| non_empty_json_str(m.get("modelId")))
        .or_else(|| model_obj.and_then(|m| non_empty_json_str(m.get("displayModelId"))))
        .or_else(|| model_obj.and_then(|m| non_empty_json_str(m.get("modelId"))));
    let configured_display = model_obj
        .and_then(|m| non_empty_json_str(m.get("displayNameShort")))
        .or_else(|| model_obj.and_then(|m| non_empty_json_str(m.get("displayName"))))
        .or_else(|| configured_id.clone());

    let mut options = Vec::new();
    if let Some(ref id) = configured_id {
        options.push(LiveModelOption {
            id: id.clone(),
            display_name: configured_display.clone().unwrap_or_else(|| id.clone()),
            subtitle: id.clone(),
            group: "primary".to_string(),
            supported_efforts: None,
        });
    }

    LiveModelCatalogSnapshot {
        options,
        configured_model_id: configured_id,
        configured_display_name: configured_display,
        configured_effort: None,
        model_efforts: HashMap::new(),
    }
}

fn load_codex_style_catalog(
    config_path: &Path,
    cache_paths: &[PathBuf],
    fallback_presets: Vec<LiveModelOption>,
) -> LiveModelCatalogSnapshot {
    let mut configured_model: Option<String> = None;
    let mut configured_effort: Option<String> = None;

    if let Ok(text) = std::fs::read_to_string(config_path) {
        for raw_line in text.lines() {
            let line = raw_line.trim();
            if line.is_empty() || line.starts_with('#') || line.starts_with('[') {
                continue;
            }
            if configured_model.is_none()
                && let Some(val) = parse_toml_string_value(line, "model")
            {
                configured_model = Some(val);
            } else if configured_effort.is_none()
                && let Some(val) = parse_toml_string_value(line, "model_reasoning_effort")
            {
                configured_effort = normalize_effort(Some(&val));
            }
        }
    }

    let mut options = Vec::new();
    let mut seen = HashSet::new();
    for cache_path in cache_paths {
        let Some(cache_json) = read_json_object(cache_path) else {
            continue;
        };
        let Some(models) = cache_json.get("models").and_then(|v| v.as_array()) else {
            continue;
        };
        let mut added_any = false;
        for item in models {
            if item
                .get("visibility")
                .and_then(|v| v.as_str())
                .is_some_and(|s| s.eq_ignore_ascii_case("hide"))
            {
                continue;
            }
            let Some(slug) =
                non_empty_json_str(item.get("slug")).or_else(|| non_empty_json_str(item.get("id")))
            else {
                continue;
            };
            let display = non_empty_json_str(item.get("display_name")).unwrap_or_else(|| slug.clone());
            let is_configured = configured_model
                .as_deref()
                .is_some_and(|c| c.eq_ignore_ascii_case(&slug));
            let supported_efforts = parse_supported_reasoning_levels(item.get("supported_reasoning_levels"));
            if seen.insert(slug.to_lowercase()) {
                options.push(LiveModelOption {
                    id: slug.clone(),
                    display_name: display,
                    subtitle: slug,
                    group: if is_configured { "primary" } else { "gateway" }.to_string(),
                    supported_efforts,
                });
                added_any = true;
            }
        }
        if added_any {
            break;
        }
    }

    if options.is_empty() {
        for fallback in fallback_presets {
            if seen.insert(fallback.id.to_lowercase()) {
                options.push(fallback);
            }
        }
    } else if let Some(ref model) = configured_model
        && !seen.contains(&model.to_lowercase())
    {
        options.insert(
            0,
            LiveModelOption {
                id: model.clone(),
                display_name: model.clone(),
                subtitle: model.clone(),
                group: "primary".to_string(),
                supported_efforts: None,
            },
        );
    }

    LiveModelCatalogSnapshot {
        options,
        configured_model_id: configured_model,
        configured_display_name: None,
        configured_effort,
        model_efforts: HashMap::new(),
    }
}

fn parse_supported_reasoning_levels(raw: Option<&Value>) -> Option<Vec<String>> {
    let levels = raw?.as_array()?;
    let mut parsed = Vec::new();
    for entry in levels {
        if let Some(eff) = normalize_effort(entry.get("effort").and_then(|v| v.as_str()))
            && !parsed.contains(&eff)
        {
            parsed.push(eff);
        }
    }
    Some(parsed)
}

fn resolve_home_override(default_home: &Path, subdir: &str, env_key: &str) -> PathBuf {
    let user_home = std::env::var("HOME").ok().map(PathBuf::from);
    if let Some(ref uh) = user_home
        && same_path(default_home, uh)
        && let Ok(env) = std::env::var(env_key)
    {
        let trimmed = env.trim();
        if !trimmed.is_empty() {
            if trimmed == "~" {
                return uh.clone();
            }
            if let Some(rest) = trimmed.strip_prefix("~/") {
                return uh.join(rest);
            }
            return PathBuf::from(trimmed);
        }
    }
    default_home.join(subdir)
}

fn same_path(a: &Path, b: &Path) -> bool {
    if a == b {
        return true;
    }
    match (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
        (Ok(ca), Ok(cb)) => ca == cb,
        _ => false,
    }
}

fn is_likely_claude_native_model(model_id: &str) -> bool {
    let lower = model_id.to_lowercase();
    lower.starts_with("claude-opus")
        || lower.starts_with("claude-fable")
        || lower.starts_with("claude-sonnet")
        || lower.starts_with("claude-haiku")
}

fn read_json_object(path: &Path) -> Option<serde_json::Map<String, Value>> {
    let data = std::fs::read(path).ok()?;
    let val: Value = serde_json::from_slice(&data).ok()?;
    val.as_object().cloned()
}

fn non_empty_json_str(v: Option<&Value>) -> Option<String> {
    let s = v?.as_str()?.trim();
    if s.is_empty() {
        None
    } else {
        Some(s.to_string())
    }
}

fn parse_toml_string_value(line: &str, key: &str) -> Option<String> {
    let after_key = line.strip_prefix(key)?.trim_start();
    let value_part = after_key.strip_prefix('=')?.trim_start();
    let rest = value_part.strip_prefix('"')?;
    let end = rest.find('"')?;
    let value = &rest[..end];
    if value.is_empty() {
        None
    } else {
        Some(value.to_string())
    }
}

fn read_tail_utf8(path: &Path, max_bytes: usize) -> Option<String> {
    let mut file = File::open(path).ok()?;
    let size = file.seek(SeekFrom::End(0)).ok()?;
    let offset = size.saturating_sub(max_bytes as u64);
    file.seek(SeekFrom::Start(offset)).ok()?;
    let mut data = Vec::new();
    file.read_to_end(&mut data).ok()?;
    if data.is_empty() {
        return None;
    }
    let mut text = String::from_utf8_lossy(&data).into_owned();
    if offset > 0
        && let Some(first_nl) = text.find('\n')
    {
        text = text[first_nl + 1..].to_string();
    }
    Some(text)
}

// MARK: - Codex Rollout Rate-Limits Fallback

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CodexRateLimitWindow {
    pub used_percent: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_minutes: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resets_at_secs: Option<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CodexRolloutRateLimitsSnapshot {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plan_type: Option<String>,
    pub record_timestamp_secs: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub primary: Option<CodexRateLimitWindow>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secondary: Option<CodexRateLimitWindow>,
}

fn json_f64(value: Option<&Value>) -> Option<f64> {
    match value? {
        Value::Number(n) => n.as_f64(),
        Value::String(s) => s.trim().parse::<f64>().ok(),
        _ => None,
    }
}

fn parse_rate_limit_timestamp_secs(value: Option<&Value>) -> Option<f64> {
    let raw = json_f64(value)?;
    if raw > 1_000_000_000_000.0 {
        Some(raw / 1000.0)
    } else if raw > 0.0 {
        Some(raw)
    } else {
        None
    }
}

fn parse_rate_limit_window(raw: Option<&Value>) -> Option<CodexRateLimitWindow> {
    let obj = raw?.as_object()?;
    let used_percent = json_f64(obj.get("used_percent").or_else(|| obj.get("usedPercent")))?;
    let window_minutes = json_f64(
        obj.get("window_minutes")
            .or_else(|| obj.get("windowDurationMins")),
    )
    .map(|v| v as i64);
    let resets_at_secs = parse_rate_limit_timestamp_secs(
        obj.get("resets_at").or_else(|| obj.get("resetsAt")),
    );
    Some(CodexRateLimitWindow {
        used_percent,
        window_minutes,
        resets_at_secs,
    })
}

/// Parses the newest `token_count`/`token_usage` `rate_limits` block from a
/// Codex rollout JSONL chunk.
pub fn parse_codex_rollout_rate_limits(
    jsonl: &str,
    fallback_secs: f64,
) -> Option<CodexRolloutRateLimitsSnapshot> {
    for line in jsonl.split('\n').rev() {
        let trimmed = line.trim();
        if trimmed.is_empty() || !trimmed.contains("rate_limits") {
            continue;
        }
        let Ok(json) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let payload = json.get("payload").filter(|v| v.is_object()).unwrap_or(&json);
        let kind = payload
            .get("type")
            .or_else(|| json.get("type"))
            .and_then(|v| v.as_str());
        if kind != Some("token_count") && kind != Some("token_usage") {
            continue;
        }
        let Some(rate_limits) = payload
            .get("rate_limits")
            .or_else(|| json.get("rate_limits"))
            .and_then(|v| v.as_object())
        else {
            continue;
        };
        let primary = parse_rate_limit_window(rate_limits.get("primary"));
        let secondary = parse_rate_limit_window(rate_limits.get("secondary"));
        if primary.is_none() && secondary.is_none() {
            continue;
        }
        let plan_type = rate_limits
            .get("plan_type")
            .or_else(|| rate_limits.get("planType"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string);
        let record_timestamp_secs = json
            .get("timestamp")
            .and_then(|v| v.as_str())
            .and_then(|raw| chrono::DateTime::parse_from_rfc3339(raw).ok())
            .map(|dt| dt.timestamp() as f64 + f64::from(dt.timestamp_subsec_nanos()) / 1e9)
            .unwrap_or(fallback_secs);
        return Some(CodexRolloutRateLimitsSnapshot {
            plan_type,
            record_timestamp_secs,
            primary,
            secondary,
        });
    }
    None
}

/// Scans the 5 most recently modified Codex rollout files under
/// `$CODEX_HOME/sessions` (or `~/.codex/sessions`), reading at most 128 KiB
/// from the tail of each to recover the latest cached `rate_limits`.
pub fn load_latest_codex_rollout_rate_limits(
    codex_home: Option<&Path>,
) -> Option<CodexRolloutRateLimitsSnapshot> {
    let sessions_dir = match codex_home {
        Some(h) if !h.as_os_str().is_empty() => h.join("sessions"),
        _ => {
            let home = std::env::var("HOME").ok().map(PathBuf::from)?;
            resolve_home_override(&home, ".codex", "CODEX_HOME").join("sessions")
        }
    };
    if !sessions_dir.is_dir() {
        return None;
    }

    let mut candidates: Vec<(PathBuf, f64)> = Vec::new();
    let mut stack: Vec<(PathBuf, usize)> = vec![(sessions_dir, 0)];
    while let Some((dir, depth)) = stack.pop() {
        if depth > 6 {
            continue;
        }
        let Ok(entries) = std::fs::read_dir(&dir) else {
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
                && let Ok(meta) = entry.metadata()
                && meta.is_file()
            {
                let mtime = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_secs_f64())
                    .unwrap_or(0.0);
                candidates.push((path, mtime));
            }
        }
    }

    candidates.sort_by(|a, b| b.1.total_cmp(&a.1));
    for (path, mtime) in candidates.into_iter().take(5) {
        let Some(tail) = read_tail_utf8(&path, 128 * 1024) else {
            continue;
        };
        if let Some(snapshot) = parse_codex_rollout_rate_limits(&tail, mtime) {
            return Some(snapshot);
        }
    }
    None
}

// MARK: - Antigravity Uploaded Media Turns

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AgyTranscriptMediaItem {
    pub path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mime_type: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AgyTranscriptMediaTurn {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    pub text: String,
    pub media: Vec<AgyTranscriptMediaItem>,
}

const MAX_AGY_MEDIA_ATTACHMENTS_PER_TURN: usize = 16;

/// Returns true when an Antigravity `USER_INPUT` row references at least one
/// uploaded media file (via structured `media` array or `<ADDITIONAL_METADATA>`).
pub(crate) fn has_agy_turn_media(json: &Value, raw_content: &str) -> bool {
    !extract_agy_turn_media_items(json, raw_content).is_empty()
}

/// Extracts Antigravity `USER_INPUT` turns containing uploaded media
/// (images, videos, audio, PDFs, or arbitrary files) from `transcript.jsonl`
/// or `transcript_full.jsonl`.
pub fn extract_agy_media_turns(path: &Path) -> Vec<AgyTranscriptMediaTurn> {
    let Ok(file) = File::open(path) else {
        return Vec::new();
    };
    let reader = BufReader::new(file);
    let mut full_cursor = crate::transcript_paths::AgyFullStepCursor::new(path);
    let mut turns = Vec::new();
    let mut turn_index = 0usize;

    for line in reader.lines().map_while(Result::ok) {
        let trimmed = line.trim_end_matches('\r');
        if trimmed.is_empty() || !trimmed.contains("USER_INPUT") {
            continue;
        }
        let Ok(json) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        if json.get("type").and_then(|v| v.as_str()) != Some("USER_INPUT") {
            continue;
        }
        let step_index = json.get("step_index").and_then(|v| v.as_i64());
        let compact_content = json
            .get("content")
            .or_else(|| json.get("text"))
            .or_else(|| json.get("prompt"))
            .and_then(|v| v.as_str())
            .unwrap_or_default();
        let needs_full = crate::transcript_paths::json_has_truncated_field(
            &json,
            &["content", "text", "prompt"],
        ) || crate::transcript_paths::text_contains_truncation_marker(compact_content);
        let recovered = if needs_full {
            step_index.and_then(|idx| full_cursor.load_step(idx))
        } else {
            None
        };
        let effective_json = recovered.as_ref().unwrap_or(&json);
        let raw_content = effective_json
            .get("content")
            .or_else(|| effective_json.get("text"))
            .or_else(|| effective_json.get("prompt"))
            .and_then(|v| v.as_str())
            .unwrap_or(compact_content);
        let media = extract_agy_turn_media_items(effective_json, raw_content);
        let cleaned = strip_prompt_wrappers(raw_content);
        if (cleaned.is_empty() && media.is_empty())
            || (!cleaned.is_empty() && crate::prompt_helpers::is_internal_user_text(&cleaned))
        {
            continue;
        }
        turn_index += 1;
        if media.is_empty() {
            continue;
        }
        let turn_id = step_index
            .map(|idx| format!("agy-step-{idx}"))
            .or_else(|| Some(format!("agy-turn-{turn_index}")));
        turns.push(AgyTranscriptMediaTurn {
            turn_id,
            text: cleaned,
            media,
        });
    }
    turns
}

fn normalize_media_file_path(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.contains('\0') {
        return None;
    }
    let decoded = if let Some(rest) = trimmed.strip_prefix("file://") {
        let without_host = rest
            .strip_prefix("localhost")
            .unwrap_or(rest);
        if !without_host.starts_with('/') {
            return None;
        }
        percent_decode_path(without_host)
    } else if trimmed.starts_with('/') {
        trimmed.to_string()
    } else {
        return None;
    };
    if decoded.is_empty() || decoded.contains('\0') {
        return None;
    }
    Some(crate::project_catalog::normalize_lexical_path(&decoded))
}

fn percent_decode_path(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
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

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn push_agy_media_item(
    items: &mut Vec<AgyTranscriptMediaItem>,
    seen: &mut HashSet<String>,
    raw_path: &str,
    mime_type: Option<&str>,
) {
    if items.len() >= MAX_AGY_MEDIA_ATTACHMENTS_PER_TURN {
        return;
    }
    let Some(parsed_path) = normalize_media_file_path(raw_path) else {
        return;
    };
    if !seen.insert(parsed_path.clone()) {
        return;
    }
    let normalized_mime = mime_type
        .map(|m| m.trim().to_ascii_lowercase())
        .filter(|m| !m.is_empty());
    items.push(AgyTranscriptMediaItem {
        path: parsed_path,
        mime_type: normalized_mime,
    });
}

fn extract_agy_turn_media_items(json: &Value, raw_content: &str) -> Vec<AgyTranscriptMediaItem> {
    let mut items: Vec<AgyTranscriptMediaItem> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();

    if let Some(media_arr) = json.get("media").and_then(|v| v.as_array()) {
        for entry in media_arr {
            let mime = entry.get("mime_type").and_then(|v| v.as_str());
            let uri = entry
                .get("uri")
                .or_else(|| entry.get("path"))
                .and_then(|v| v.as_str());
            if let Some(uri) = uri {
                push_agy_media_item(&mut items, &mut seen, uri, mime);
            }
        }
    }

    if items.is_empty()
        && let Some(meta_start) = raw_content.find("<ADDITIONAL_METADATA>")
    {
        let after_start = &raw_content[meta_start + "<ADDITIONAL_METADATA>".len()..];
        if let Some(meta_end) = after_start.find("</ADDITIONAL_METADATA>") {
            let meta = &after_start[..meta_end];
            let mut in_uploaded_section = false;
            for raw_line in meta.lines() {
                let line = raw_line.trim();
                if line.starts_with("The user has uploaded ") {
                    in_uploaded_section = true;
                    continue;
                }
                if !in_uploaded_section {
                    continue;
                }
                if let Some(candidate) = line.strip_prefix("- ") {
                    push_agy_media_item(&mut items, &mut seen, candidate, None);
                } else if !line.is_empty() {
                    in_uploaded_section = false;
                }
            }
        }
    }

    items
}

#[cfg(test)]
mod extra_signal_tests {
    use super::*;

    #[test]
    fn parses_codex_rollout_rate_limits_from_latest_token_count() {
        let jsonl = concat!(
            r#"{"timestamp":"2026-12-10T01:00:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"plan_type":"free","primary":{"used_percent":10,"window_minutes":43200,"resets_at":1799475401}}}}"#,
            "\n",
            r#"{"timestamp":"2026-12-10T02:00:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"plan_type":"plus","primary":{"used_percent":25.5,"window_minutes":300,"resets_at":1799475401},"secondary":{"used_percent":60,"window_minutes":10080}}}}"#,
            "\n"
        );
        let parsed = parse_codex_rollout_rate_limits(jsonl, 1000.0).unwrap();
        assert_eq!(parsed.plan_type.as_deref(), Some("plus"));
        assert_eq!(parsed.primary.as_ref().unwrap().used_percent, 25.5);
        assert_eq!(parsed.primary.as_ref().unwrap().window_minutes, Some(300));
        assert_eq!(parsed.secondary.as_ref().unwrap().used_percent, 60.0);
    }

    #[test]
    fn extracts_agy_media_turns_from_structured_and_metadata_formats() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-agy-media-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();
        let path = tmp.join("transcript.jsonl");
        std::fs::write(
            &path,
            concat!(
                r#"{"step_index":1,"type":"USER_INPUT","content":"<USER_REQUEST>\nCheck shot\n</USER_REQUEST>","media":[{"mime_type":"image/png","uri":"/tmp/shot.png"}]}"#,
                "\n",
                r#"{"step_index":2,"type":"USER_INPUT","content":"<USER_REQUEST>\nWatch clip\n</USER_REQUEST><ADDITIONAL_METADATA>\nThe user has uploaded 1 video:\n- /tmp/clip%201.mp4\n</ADDITIONAL_METADATA>"}"#,
                "\n"
            ),
        )
        .unwrap();

        let turns = extract_agy_media_turns(&path);
        assert_eq!(turns.len(), 2);
        assert_eq!(turns[0].turn_id.as_deref(), Some("agy-step-1"));
        assert_eq!(turns[0].text, "Check shot");
        assert_eq!(turns[0].media[0].path, "/tmp/shot.png");
        assert_eq!(turns[0].media[0].mime_type.as_deref(), Some("image/png"));
        assert_eq!(turns[1].turn_id.as_deref(), Some("agy-step-2"));
        assert_eq!(turns[1].text, "Watch clip");
        assert_eq!(turns[1].media[0].path, "/tmp/clip%201.mp4");

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
