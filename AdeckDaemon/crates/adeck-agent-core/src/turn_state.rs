//! Canonical Agent turn-lifecycle, completion/interruption detection,
//! subagent disk-state inspection, and incremental JSONL transcript tailing.
//!
//! All macOS HUD, sidebar, Web, and daemon consumers query `adeck-daemon`
//! (`/v1/agent-core/turn/*` and `/v1/agent-core/transcript/tail-*`) backed by
//! this module so transcript status semantics live in one place.

use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use chrono::DateTime;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::prompt_helpers::{
    PromptProvenance, formatted_claude_slash_command_prompt, is_claude_local_command_text,
    is_internal_user_text, strip_prompt_wrappers, user_prompt_provenance,
};

/// Default upper bound on any single buffered JSONL line (4 MiB).
/// Lines longer than this are discarded until the next newline so a single
/// malformed or huge blob cannot grow memory without bound.
pub const DEFAULT_MAX_LINE_BYTES: usize = 4 * 1024 * 1024;

const TAIL_READ_BYTES: u64 = 128 * 1024;
const ACTIVITY_TAIL_READ_BYTES: u64 = 64 * 1024;
const STREAM_READ_CHUNK_BYTES: usize = 64 * 1024;
const TURN_ENDED_PREFIX: &[u8] = br#"{"type":"turn_ended""#;
const MAX_DELTA_MESSAGES: usize = 24;

/// A lifecycle marker observed in a transcript or rollout.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TurnEvent {
    /// `"started"` or `"completed"`.
    pub kind: String,
    /// Unix epoch seconds.
    pub timestamp_secs: f64,
    /// True when the turn terminated due to user interrupt/cancel or error
    /// rather than normal completion.
    #[serde(default)]
    pub interrupted: bool,
}

impl TurnEvent {
    pub fn started(timestamp_secs: f64) -> Self {
        Self {
            kind: "started".to_string(),
            timestamp_secs,
            interrupted: false,
        }
    }

    pub fn completed(timestamp_secs: f64, interrupted: bool) -> Self {
        Self {
            kind: "completed".to_string(),
            timestamp_secs,
            interrupted,
        }
    }
}

/// On-disk lifecycle state observed for a tracked Claude subagent.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SubagentDiskState {
    /// `"finished"`, `"active"`, or `"unknown"`.
    pub state: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_modified_secs: Option<f64>,
}

/// A single ordered user/assistant message observed in an incremental JSONL tail delta.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TailMessage {
    pub is_user: bool,
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp_secs: Option<f64>,
}

/// Incremental delta emitted while scanning or tailing a JSONL transcript.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct TranscriptTailDelta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_user_prompt: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_assistant_message: Option<String>,
    /// Chronologically ordered visible messages observed in this delta so
    /// downstream consumers preserve interleaving across turns (`U1 -> A1 -> U2`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub messages: Vec<TailMessage>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latest_turn_event: Option<TurnEvent>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_title_source: Option<String>,
    #[serde(default)]
    pub title_updated_after_last_prompt: bool,
}

impl TranscriptTailDelta {
    pub fn push_message(&mut self, is_user: bool, text: String, timestamp_secs: Option<f64>) {
        if self
            .messages
            .last()
            .is_some_and(|last| last.is_user == is_user && last.text == text)
        {
            return;
        }
        self.messages.push(TailMessage {
            is_user,
            text,
            timestamp_secs,
        });
        if self.messages.len() > MAX_DELTA_MESSAGES {
            let overflow = self.messages.len() - MAX_DELTA_MESSAGES;
            self.messages.drain(0..overflow);
        }
    }

    pub fn is_empty(&self) -> bool {
        self.last_user_prompt.is_none()
            && self.last_assistant_message.is_none()
            && self.messages.is_empty()
            && self.latest_turn_event.is_none()
            && self.session_title.is_none()
    }
}

/// Result of scanning a raw byte buffer on newline boundaries.
#[derive(Debug, Clone, PartialEq)]
pub struct ScanLinesResult {
    pub delta: TranscriptTailDelta,
    pub trailing_fragment: Vec<u8>,
}

/// Combined on-disk completion and activity probe returned by `/v1/agent-core/turn/completion`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct TurnCompletionResult {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub completion: Option<TurnEvent>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub activity_secs: Option<f64>,
}

// MARK: - Timestamp & Source Normalization Helpers

fn now_epoch_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn file_mtime_secs(path: &Path) -> Option<f64> {
    let meta = std::fs::metadata(path).ok()?;
    let modified = meta.modified().ok()?;
    modified
        .duration_since(UNIX_EPOCH)
        .ok()
        .map(|d| d.as_secs_f64())
}

fn file_inode_size_mtime(path: &Path) -> Option<(u64, u64, f64)> {
    let meta = std::fs::metadata(path).ok()?;
    #[cfg(unix)]
    let inode = {
        use std::os::unix::fs::MetadataExt;
        meta.ino()
    };
    #[cfg(not(unix))]
    let inode = 0;
    let size = meta.len();
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0);
    Some((inode, size, mtime))
}

pub fn normalize_turn_source(source: &str) -> String {
    let lowered = source.trim().to_ascii_lowercase();
    match lowered.as_str() {
        "agy" | "google-antigravity" | "googleantigravity" | "google antigravity"
        | "google-anti-gravity" | "antigravity-ide" | "antigravity-cli" => {
            "google-antigravity".to_string()
        }
        "claude-code" | "claudecode" => "claude".to_string(),
        "trae-cli" | "trae_cli" | "traex" => "traecli".to_string(),
        "cursor-agent" | "cursor_cli" => "cursor-cli".to_string(),
        _ => lowered,
    }
}

pub fn parse_timestamp_value(val: Option<&Value>) -> Option<f64> {
    let v = val?;
    if let Some(s) = v.as_str() {
        return parse_iso8601_secs(s);
    }
    if let Some(n) = v.as_f64() {
        if !n.is_finite() {
            return None;
        }
        // Heuristic: milliseconds vs seconds.
        return Some(if n > 1e12 { n / 1000.0 } else { n });
    }
    if let Some(n) = v.as_i64() {
        let f = n as f64;
        return Some(if f > 1e12 { f / 1000.0 } else { f });
    }
    None
}

pub fn parse_iso8601_secs(raw: &str) -> Option<f64> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let dt = DateTime::parse_from_rfc3339(trimmed).ok()?;
    Some(dt.timestamp() as f64 + (dt.timestamp_subsec_nanos() as f64 / 1_000_000_000.0))
}

fn read_tail_string(path: &Path, max_bytes: u64) -> Option<String> {
    let mut file = File::open(path).ok()?;
    let size = file.metadata().ok()?.len();
    if size > max_bytes {
        file.seek(SeekFrom::Start(size - max_bytes)).ok()?;
    }
    let mut buf = Vec::new();
    file.read_to_end(&mut buf).ok()?;
    Some(String::from_utf8_lossy(&buf).into_owned())
}

pub fn extract_text_from_content(content: Option<&Value>) -> Option<String> {
    let val = content?;
    if let Some(raw) = val.as_str() {
        let trimmed = raw.trim();
        return if trimmed.is_empty() {
            None
        } else {
            Some(trimmed.to_string())
        };
    }
    if let Some(blocks) = val.as_array() {
        let mut parts = Vec::new();
        for block in blocks {
            if matches!(
                block.get("type").and_then(|v| v.as_str()),
                Some("text" | "input_text" | "output_text")
            ) && let Some(text) = block.get("text").and_then(|v| v.as_str())
            {
                let trimmed = text.trim();
                if !trimmed.is_empty() {
                    parts.push(trimmed);
                }
            }
        }
        if !parts.is_empty() {
            return Some(parts.join("\n"));
        }
    }
    None
}

// MARK: - Turn Completion & Interruption Detection

/// Best-effort terminal turn event (including interruption semantics) plus
/// optional disk activity timestamp for a transcript path or inline tail.
pub fn latest_turn_completion(
    source: &str,
    transcript_path: Option<&Path>,
    tail: Option<&str>,
    include_activity: bool,
) -> TurnCompletionResult {
    let normalized = normalize_turn_source(source);

    let (resolved_tail, file_mtime) = if let Some(inline) = tail {
        (Some(inline.to_string()), None)
    } else if let Some(path) = transcript_path {
        let mtime = file_mtime_secs(path);
        let text = read_tail_string(path, TAIL_READ_BYTES);
        (text, mtime)
    } else {
        (None, None)
    };

    let activity_secs = if include_activity {
        compute_activity_secs(resolved_tail.as_deref(), file_mtime)
    } else {
        None
    };

    let Some(resolved_tail) = resolved_tail.filter(|s| !s.is_empty()) else {
        return TurnCompletionResult {
            completion: None,
            activity_secs,
        };
    };

    let completion = match normalized.as_str() {
        "traecli" | "trae" | "traecn" | "codex" => codex_rollout_latest_turn_event(&resolved_tail)
            .filter(|ev| ev.kind == "completed"),
        "cursor" | "cursor-cli" => {
            // When reading from disk, anchor completion to the file's real
            // modification time (never `now`) so an older turn's `turn_ended`
            // marker cannot masquerade as a brand-new completion.
            let fallback = if tail.is_some() {
                Some(now_epoch_secs())
            } else {
                file_mtime
            };
            cursor_latest_completion(&resolved_tail, fallback)
        }
        "google-antigravity" => {
            let disk_mtime = if tail.is_some() { None } else { file_mtime };
            antigravity_latest_completion(&resolved_tail, disk_mtime)
        }
        "qoder" | "qoder-cli" => qoder_latest_completion(&resolved_tail),
        "codebuddy" | "codybuddycn" => codebuddy_latest_completion(&resolved_tail),
        _ => claude_latest_completion(&resolved_tail),
    };

    TurnCompletionResult {
        completion,
        activity_secs,
    }
}

/// On-disk activity signal: max of file mtime and latest ISO-8601 timestamp in tail.
pub fn transcript_disk_activity_secs(path: &Path) -> Option<f64> {
    let mtime = file_mtime_secs(path);
    let tail = read_tail_string(path, ACTIVITY_TAIL_READ_BYTES);
    compute_activity_secs(tail.as_deref(), mtime)
}

fn compute_activity_secs(tail: Option<&str>, file_mtime: Option<f64>) -> Option<f64> {
    let latest_in_tail = tail.and_then(latest_timestamp_in_tail);
    match (file_mtime, latest_in_tail) {
        (Some(a), Some(b)) => Some(a.max(b)),
        (Some(a), None) => Some(a),
        (None, Some(b)) => Some(b),
        (None, None) => None,
    }
}

pub fn latest_timestamp_in_tail(tail: &str) -> Option<f64> {
    let mut latest: Option<f64> = None;
    for line in tail.split('\n') {
        if line.is_empty() {
            continue;
        }
        let Ok(json) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let candidates = [
            json.get("timestamp"),
            json.get("payload").and_then(|p| p.get("timestamp")),
            json.get("created_at"),
        ];
        for cand in candidates {
            if let Some(raw) = cand.and_then(|v| v.as_str())
                && let Some(ts) = parse_iso8601_secs(raw)
                && latest.is_none_or(|prev| ts > prev)
            {
                latest = Some(ts);
            }
        }
    }
    latest
}

// MARK: - Claude Completion & Subagent Disk State

fn claude_user_line_text(json: &Value) -> Option<String> {
    let content = json.get("message")?.get("content")?;
    extract_text_from_content(Some(content))
}

fn is_claude_user_interrupt_text(text: Option<&str>) -> bool {
    let Some(raw) = text else { return false };
    let trimmed = raw.trim();
    trimmed == "[Request interrupted by user]"
        || trimmed == "[Request interrupted by user for tool use]"
}

pub fn claude_latest_completion(transcript_tail: &str) -> Option<TurnEvent> {
    let mut last_user_at: Option<f64> = None;
    let mut completion: Option<TurnEvent> = None;

    for line in transcript_tail.split('\n') {
        if line.is_empty() {
            continue;
        }
        if !line.contains("\"user\"")
            && !line.contains("\"end_turn\"")
            && !line.contains("\"turn_duration\"")
        {
            continue;
        }
        let Ok(json) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let kind = json.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let ts = parse_timestamp_value(json.get("timestamp"));

        if kind == "user" {
            let text = claude_user_line_text(&json);
            if is_claude_user_interrupt_text(text.as_deref()) {
                let at = ts.unwrap_or_else(now_epoch_secs);
                if last_user_at.is_none_or(|u| at >= u) {
                    completion = Some(TurnEvent::completed(at, true));
                }
                continue;
            }
            if text
                .as_deref()
                .is_some_and(is_claude_local_command_text)
            {
                continue;
            }
            last_user_at = ts.or(last_user_at).or(Some(f64::NEG_INFINITY));
            completion = None;
            continue;
        }

        if kind == "assistant"
            && json
                .get("message")
                .and_then(|m| m.get("stop_reason"))
                .and_then(|v| v.as_str())
                == Some("end_turn")
        {
            let at = ts.unwrap_or_else(now_epoch_secs);
            if last_user_at.is_none_or(|u| at >= u) {
                completion = Some(TurnEvent::completed(at, false));
            }
            continue;
        }

        if kind == "system"
            && json.get("subtype").and_then(|v| v.as_str()) == Some("turn_duration")
        {
            let pending_bg = json
                .get("pendingBackgroundAgentCount")
                .and_then(|v| v.as_i64())
                .unwrap_or(0);
            if pending_bg > 0 {
                completion = None;
            } else {
                let at = ts.unwrap_or_else(now_epoch_secs);
                if last_user_at.is_none_or(|u| at >= u) {
                    completion = Some(TurnEvent::completed(at, false));
                }
            }
        }
    }

    completion
}

pub fn claude_subagent_disk_state(transcript_path: &Path, agent_id: &str) -> SubagentDiskState {
    if agent_id.is_empty() {
        return SubagentDiskState {
            state: "unknown".to_string(),
            last_modified_secs: None,
        };
    }
    let path_str = transcript_path.to_string_lossy();
    let session_dir = if let Some(stripped) = path_str.strip_suffix(".jsonl") {
        PathBuf::from(stripped)
    } else {
        transcript_path.with_extension("")
    };
    let subagents_dir = session_dir.join("subagents");
    let candidates: Vec<String> = if agent_id.starts_with("agent-") {
        vec![agent_id.to_string()]
    } else {
        vec![format!("agent-{agent_id}"), agent_id.to_string()]
    };

    for base in &candidates {
        let meta_path = subagents_dir.join(format!("{base}.meta.json"));
        if let Ok(bytes) = std::fs::read(&meta_path)
            && let Ok(json) = serde_json::from_slice::<Value>(&bytes)
            && (json.get("finished").and_then(|v| v.as_bool()) == Some(true)
                || json.get("stoppedByUser").and_then(|v| v.as_bool()) == Some(true))
        {
            return SubagentDiskState {
                state: "finished".to_string(),
                last_modified_secs: None,
            };
        }
    }

    for base in &candidates {
        let jsonl_path = subagents_dir.join(format!("{base}.jsonl"));
        if jsonl_path.exists() {
            return SubagentDiskState {
                state: "active".to_string(),
                last_modified_secs: file_mtime_secs(&jsonl_path),
            };
        }
    }

    SubagentDiskState {
        state: "unknown".to_string(),
        last_modified_secs: None,
    }
}

// MARK: - Antigravity (`agy`) Completion & Interruption Detection

fn is_antigravity_interrupted_planner_status(status: &str) -> bool {
    matches!(status, "CANCELED" | "CANCELLED" | "ERROR" | "FAILED")
}

fn is_antigravity_canceled_generic_status(status: &str) -> bool {
    matches!(status, "CANCELED" | "CANCELLED")
}

fn parse_antigravity_completed_at(content: Option<&str>) -> Option<f64> {
    let content = content?;
    if !content.contains("Completed At:") {
        return None;
    }
    for line in content.split('\n').take(6) {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("Completed At:")
            && let Some(parsed) = parse_iso8601_secs(rest.trim())
        {
            return Some(parsed);
        }
    }
    None
}

pub fn antigravity_step_timestamp(json: &Value) -> Option<f64> {
    if let Some(completed) =
        parse_antigravity_completed_at(json.get("content").and_then(|v| v.as_str()))
    {
        return Some(completed);
    }
    parse_timestamp_value(json.get("created_at"))
        .or_else(|| parse_timestamp_value(json.get("timestamp")))
}

/// Classify a single Antigravity JSONL record as an interrupted turn end.
/// Normal `PLANNER_RESPONSE` (`DONE`) returns `None` here so live tailing never
/// races ahead of Antigravity's `Stop` hook (which carries `fullyIdle` and
/// triggers completion notifications).
pub fn antigravity_interrupted_turn_event(json: &Value) -> Option<TurnEvent> {
    let kind = json.get("type").and_then(|v| v.as_str())?;
    let status = json
        .get("status")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_ascii_uppercase();
    match kind {
        "PLANNER_RESPONSE" if is_antigravity_interrupted_planner_status(&status) => {}
        "GENERIC" if is_antigravity_canceled_generic_status(&status) => {}
        _ => return None,
    }
    let ts = antigravity_step_timestamp(json).unwrap_or_else(now_epoch_secs);
    Some(TurnEvent::completed(ts, true))
}

pub fn antigravity_latest_completion(
    transcript_tail: &str,
    file_mtime: Option<f64>,
) -> Option<TurnEvent> {
    let mut last_user_at: Option<f64> = None;
    let mut completion: Option<TurnEvent> = None;

    for line in transcript_tail.split('\n') {
        if line.is_empty() {
            continue;
        }
        let may_be_canceled_generic = line.contains("GENERIC")
            && (line.contains("CANCELED") || line.contains("CANCELLED"));
        if !line.contains("USER_INPUT")
            && !line.contains("PLANNER_RESPONSE")
            && !may_be_canceled_generic
        {
            continue;
        }
        let Ok(json) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let kind = json.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let ts = antigravity_step_timestamp(&json);

        if kind == "USER_INPUT" {
            last_user_at = ts.or(last_user_at).or(Some(f64::NEG_INFINITY));
            completion = None;
            continue;
        }

        if kind == "PLANNER_RESPONSE" {
            let status = json
                .get("status")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_ascii_uppercase();
            let has_tool_calls = json
                .get("tool_calls")
                .and_then(|v| v.as_array())
                .is_some_and(|arr| !arr.is_empty());

            if is_antigravity_interrupted_planner_status(&status) {
                let at = ts.unwrap_or_else(now_epoch_secs);
                if last_user_at.is_none_or(|u| at >= u) {
                    completion = Some(TurnEvent::completed(at, true));
                }
            } else if status == "DONE" && !has_tool_calls {
                let at = ts.unwrap_or_else(now_epoch_secs);
                if last_user_at.is_none_or(|u| at >= u) {
                    completion = Some(TurnEvent::completed(at, false));
                }
            } else {
                completion = None;
            }
            continue;
        }

        if kind == "GENERIC" {
            let status = json
                .get("status")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_ascii_uppercase();
            if is_antigravity_canceled_generic_status(&status) {
                let at = ts.unwrap_or_else(now_epoch_secs);
                if last_user_at.is_none_or(|u| at >= u) {
                    completion = Some(TurnEvent::completed(at, true));
                }
            }
        }
    }

    // Antigravity writes whole-second truncated `created_at` (step start time)
    // on `PLANNER_RESPONSE` and only flushes the line once finalized/canceled.
    // Lift disk reads to `max(step_ts, file_mtime)` so a live turn's completion
    // or cancellation never loses to a fractional-second `turnStartedAt`, while
    // an older unmodified turn file keeps its old mtime and is rejected as stale.
    if let (Some(mut ev), Some(mtime)) = (completion.clone(), file_mtime)
        && mtime > ev.timestamp_secs
    {
        ev.timestamp_secs = mtime;
        return Some(ev);
    }

    completion
}

// MARK: - Codex / TraeCLI Rollout Turn Events

pub fn codex_rollout_turn_event_from_json(json: &Value) -> Option<TurnEvent> {
    if json.get("type").and_then(|v| v.as_str()) != Some("event_msg") {
        return None;
    }
    let payload = json.get("payload")?;
    let event_type = payload.get("type").and_then(|v| v.as_str())?;
    let ts = parse_timestamp_value(json.get("timestamp"))
        .or_else(|| parse_timestamp_value(payload.get("timestamp")))?;

    match event_type {
        "task_started" => Some(TurnEvent::started(ts)),
        "task_complete" => Some(TurnEvent::completed(ts, false)),
        "turn_aborted" | "turn_failed" => Some(TurnEvent::completed(ts, true)),
        _ => None,
    }
}

fn codex_rollout_turn_event_from_line(line: &[u8]) -> Option<TurnEvent> {
    if line.is_empty() || !contains_subslice(line, br#""event_msg""#) {
        return None;
    }
    let json: Value = serde_json::from_slice(line).ok()?;
    codex_rollout_turn_event_from_json(&json)
}

pub fn codex_rollout_latest_turn_event(transcript_tail: &str) -> Option<TurnEvent> {
    let mut latest = None;
    for line in transcript_tail.split('\n') {
        if line.is_empty() {
            continue;
        }
        if let Some(ev) = codex_rollout_turn_event_from_line(line.as_bytes()) {
            latest = Some(ev);
        }
    }
    latest
}

/// Read backwards from EOF until the latest Codex/TraeCLI lifecycle marker is
/// found, skipping lines longer than `max_line_bytes`.
pub fn codex_rollout_latest_turn_event_at_path(
    path: &Path,
    max_line_bytes: usize,
) -> Option<TurnEvent> {
    let mut file = File::open(path).ok()?;
    let size = file.metadata().ok()?.len();
    if size == 0 {
        return None;
    }

    let chunk_size: u64 = 64 * 1024;
    let line_limit = max_line_bytes.max(1);
    let mut cursor = size;
    let mut partial_line: Vec<u8> = Vec::new();
    let mut discarding_oversized = false;

    while cursor > 0 {
        let read_size = chunk_size.min(cursor);
        cursor -= read_size;
        let is_start = cursor == 0;

        file.seek(SeekFrom::Start(cursor)).ok()?;
        let mut chunk = vec![0u8; read_size as usize];
        file.read_exact(&mut chunk).ok()?;

        let mut slice: &[u8] = &chunk;
        if discarding_oversized {
            let Some(last_nl) = slice.iter().rposition(|&b| b == b'\n') else {
                continue;
            };
            discarding_oversized = false;
            partial_line.clear();
            slice = &slice[..last_nl];
        }

        let Some(first_nl) = slice.iter().position(|&b| b == b'\n') else {
            if is_start {
                if slice.len() + partial_line.len() <= line_limit {
                    let mut full = Vec::with_capacity(slice.len() + partial_line.len());
                    full.extend_from_slice(slice);
                    full.extend_from_slice(&partial_line);
                    return codex_rollout_turn_event_from_line(&full);
                }
                return None;
            }
            if slice.len() + partial_line.len() > line_limit {
                partial_line.clear();
                discarding_oversized = true;
            } else {
                let mut next = Vec::with_capacity(slice.len() + partial_line.len());
                next.extend_from_slice(slice);
                next.extend_from_slice(&partial_line);
                partial_line = next;
            }
            continue;
        };

        let last_nl = slice.iter().rposition(|&b| b == b'\n').unwrap_or(first_nl);

        // 1. Check rightmost line joined with `partial_line`.
        let right = &slice[last_nl + 1..];
        if right.len() + partial_line.len() <= line_limit
            && !(right.is_empty() && partial_line.is_empty())
        {
            let mut combined = Vec::with_capacity(right.len() + partial_line.len());
            combined.extend_from_slice(right);
            combined.extend_from_slice(&partial_line);
            if let Some(ev) = codex_rollout_turn_event_from_line(&combined) {
                return Some(ev);
            }
        }
        partial_line.clear();

        // 2. Check complete interior lines in reverse order.
        if first_nl < last_nl {
            let interior = &slice[first_nl + 1..last_nl];
            for line in interior.split(|&b| b == b'\n').rev() {
                if line.len() <= line_limit
                    && let Some(ev) = codex_rollout_turn_event_from_line(line)
                {
                    return Some(ev);
                }
            }
        }

        // 3. Handle leftmost prefix before `first_nl`.
        let head = &slice[..first_nl];
        if is_start {
            if !head.is_empty() && head.len() <= line_limit {
                return codex_rollout_turn_event_from_line(head);
            }
            return None;
        }
        if head.len() > line_limit {
            discarding_oversized = true;
        } else {
            partial_line = head.to_vec();
        }
    }

    None
}

// MARK: - Cursor, Qoder & CodeBuddy Completion Detection

pub fn cursor_latest_completion(
    transcript_tail: &str,
    fallback_timestamp: Option<f64>,
) -> Option<TurnEvent> {
    let mut latest_ended: Option<bool> = None;
    let mut latest_ts: Option<f64> = None;

    for line in transcript_tail.split('\n') {
        if line.is_empty() {
            continue;
        }
        let Ok(json) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if json.get("type").and_then(|v| v.as_str()) == Some("turn_ended") {
            latest_ended = Some(true);
            latest_ts = parse_timestamp_value(json.get("timestamp"));
            continue;
        }
        if let Some(role) = json.get("role").and_then(|v| v.as_str())
            && (role == "user" || role == "assistant")
        {
            latest_ended = Some(false);
            latest_ts = parse_timestamp_value(json.get("timestamp"));
        }
    }

    if latest_ended != Some(true) {
        return None;
    }
    let ts = latest_ts.or(fallback_timestamp)?;
    Some(TurnEvent::completed(ts, false))
}

pub fn qoder_latest_completion(transcript_tail: &str) -> Option<TurnEvent> {
    let mut latest: Option<f64> = None;
    for line in transcript_tail.split('\n') {
        if line.is_empty() {
            continue;
        }
        let Ok(json) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let Some(ts) = parse_timestamp_value(json.get("timestamp")) else {
            continue;
        };
        let kind = json.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if kind == "progress"
            && let Some(data) = json.get("data")
        {
            let hook_event = data
                .get("hookEvent")
                .or_else(|| data.get("hookName"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if hook_event == "Stop" || hook_event == "SessionEnd" {
                if latest.is_none_or(|prev| ts > prev) {
                    latest = Some(ts);
                }
                continue;
            }
        }
        if kind == "assistant"
            && let Some(msg) = json.get("message")
            && msg.get("role").and_then(|v| v.as_str()) == Some("assistant")
            && extract_text_from_content(msg.get("content")).is_some()
            && latest.is_none_or(|prev| ts > prev)
        {
            latest = Some(ts);
        }
    }
    latest.map(|ts| TurnEvent::completed(ts, false))
}

pub fn codebuddy_latest_completion(transcript_tail: &str) -> Option<TurnEvent> {
    let mut latest: Option<f64> = None;
    for line in transcript_tail.split('\n') {
        if line.is_empty() {
            continue;
        }
        let Ok(json) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if json.get("type").and_then(|v| v.as_str()) != Some("message")
            || json.get("role").and_then(|v| v.as_str()) != Some("assistant")
            || json.get("status").and_then(|v| v.as_str()) != Some("completed")
            || extract_text_from_content(json.get("content")).is_none()
        {
            continue;
        }
        let Some(ts) = parse_timestamp_value(json.get("timestamp")) else {
            continue;
        };
        if latest.is_none_or(|prev| ts > prev) {
            latest = Some(ts);
        }
    }
    latest.map(|ts| TurnEvent::completed(ts, false))
}

// MARK: - Incremental JSONL Transcript Tailer & Line Scanner

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum QuickTypeKind {
    User,
    Assistant,
    EventMessage,
    ResponseItem,
    TurnEnded,
    AntigravityCanceledStep,
    CustomTitle,
    AiTitle,
    Irrelevant,
}

fn contains_subslice(haystack: &[u8], needle: &[u8]) -> bool {
    if needle.is_empty() || haystack.len() < needle.len() {
        return false;
    }
    haystack.windows(needle.len()).any(|w| w == needle)
}

fn has_exact_bytes(haystack: &[u8], start: usize, expect: &[u8]) -> bool {
    haystack
        .get(start..start + expect.len())
        .is_some_and(|slice| slice == expect)
}

fn quick_type_probe(line: &[u8]) -> QuickTypeKind {
    const TYPE_MARKER: &[u8] = br#""type":""#;
    const ROLE_MARKER: &[u8] = br#""role":""#;
    if line.len() < TYPE_MARKER.len() + 2 {
        return QuickTypeKind::Irrelevant;
    }

    let mut idx = 0usize;
    let mut fallback_role = QuickTypeKind::Irrelevant;
    let total = line.len();

    while idx + TYPE_MARKER.len() <= total {
        if has_exact_bytes(line, idx, TYPE_MARKER) {
            let value_start = idx + TYPE_MARKER.len();
            if value_start < total {
                match line[value_start] {
                    b'u' if has_exact_bytes(line, value_start, br#"user""#) => {
                        return QuickTypeKind::User;
                    }
                    b'U' if has_exact_bytes(line, value_start, br#"USER_INPUT""#) => {
                        return QuickTypeKind::User;
                    }
                    b'a' if has_exact_bytes(line, value_start, br#"assistant""#) => {
                        return QuickTypeKind::Assistant;
                    }
                    b'a' if has_exact_bytes(line, value_start, br#"ai-title""#) => {
                        return QuickTypeKind::AiTitle;
                    }
                    b'c' if has_exact_bytes(line, value_start, br#"custom-title""#) => {
                        return QuickTypeKind::CustomTitle;
                    }
                    b'e' if has_exact_bytes(line, value_start, br#"event_msg""#) => {
                        return QuickTypeKind::EventMessage;
                    }
                    b'r' if has_exact_bytes(line, value_start, br#"response_item""#) => {
                        return QuickTypeKind::ResponseItem;
                    }
                    b'G' if has_exact_bytes(line, value_start, br#"GENERIC""#)
                        && (contains_subslice(line, b"CANCELED")
                            || contains_subslice(line, b"CANCELLED")) =>
                    {
                        return QuickTypeKind::AntigravityCanceledStep;
                    }
                    b'P' if has_exact_bytes(line, value_start, br#"PLANNER_RESPONSE""#) => {
                        return QuickTypeKind::Assistant;
                    }
                    b't' if has_exact_bytes(line, value_start, br#"turn_ended""#) => {
                        return QuickTypeKind::TurnEnded;
                    }
                    _ => {}
                }
            }
            idx = value_start + 1;
            continue;
        }

        if fallback_role == QuickTypeKind::Irrelevant
            && idx + ROLE_MARKER.len() <= total
            && has_exact_bytes(line, idx, ROLE_MARKER)
        {
            let value_start = idx + ROLE_MARKER.len();
            if value_start < total {
                match line[value_start] {
                    b'u' if has_exact_bytes(line, value_start, br#"user""#) => {
                        fallback_role = QuickTypeKind::User;
                    }
                    b'a' if has_exact_bytes(line, value_start, br#"assistant""#) => {
                        fallback_role = QuickTypeKind::Assistant;
                    }
                    _ => {}
                }
            }
            idx = value_start + 1;
            continue;
        }

        idx += 1;
    }

    fallback_role
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum VisibleRole {
    User,
    Assistant,
}

fn visible_message(json: &Value) -> Option<(VisibleRole, String)> {
    if json.get("isMeta").and_then(|v| v.as_bool()) == Some(true)
        || json.get("isSidechain").and_then(|v| v.as_bool()) == Some(true)
        || json.get("is_sidechain").and_then(|v| v.as_bool()) == Some(true)
        || json.get("renderedRole").and_then(|v| v.as_str()) == Some("system")
        || json.get("toolUseResult").is_some_and(|v| !v.is_null())
        || json
            .get("sourceToolAssistantUUID")
            .is_some_and(|v| !v.is_null())
    {
        return None;
    }

    let kind = if let Some(t) = json.get("type").and_then(|v| v.as_str()) {
        t
    } else if let Some(role) = json.get("role").and_then(|v| v.as_str())
        && (role == "user" || role == "assistant")
    {
        role
    } else {
        return None;
    };

    let message = json.get("message").filter(|v| v.is_object()).unwrap_or(json);

    match kind {
        "user" | "USER_INPUT" => {
            let provenance = user_prompt_provenance(json);
            if provenance == PromptProvenance::NonHuman {
                return None;
            }
            let has_provenance = provenance == PromptProvenance::Human;
            let raw_text = extract_text_from_content(message.get("content"))?;
            if is_claude_local_command_text(&raw_text) {
                return None;
            }
            if let Some(formatted) = formatted_claude_slash_command_prompt(&raw_text) {
                return Some((VisibleRole::User, formatted));
            }
            if !has_provenance && is_internal_user_text(&raw_text) {
                return None;
            }
            let text = strip_prompt_wrappers(&raw_text);
            if text.is_empty() || is_claude_local_command_text(&text) {
                return None;
            }
            if !has_provenance && is_internal_user_text(&text) {
                return None;
            }
            Some((VisibleRole::User, text))
        }
        "assistant" | "PLANNER_RESPONSE" => {
            let text = extract_text_from_content(message.get("content"))?;
            Some((VisibleRole::Assistant, text))
        }
        _ => None,
    }
}

fn codex_event_message(json: &Value) -> Option<(VisibleRole, String)> {
    if json.get("type").and_then(|v| v.as_str()) != Some("event_msg") {
        return None;
    }
    let payload = json.get("payload")?;
    let event_type = payload.get("type").and_then(|v| v.as_str())?;

    match event_type {
        "user_message" => {
            let raw = payload.get("message").and_then(|v| v.as_str())?;
            let text = strip_prompt_wrappers(raw);
            if text.is_empty() || is_internal_user_text(&text) {
                return None;
            }
            Some((VisibleRole::User, text))
        }
        "agent_message" => {
            let raw = payload.get("message").and_then(|v| v.as_str())?;
            let text = raw.trim();
            if text.is_empty() {
                return None;
            }
            Some((VisibleRole::Assistant, text.to_string()))
        }
        "item_completed" => {
            let item = payload.get("item")?;
            let role = match item.get("type").and_then(|v| v.as_str())? {
                "UserMessage" => VisibleRole::User,
                "AgentMessage" => VisibleRole::Assistant,
                _ => return None,
            };
            let mut parts = Vec::new();
            if let Some(blocks) = item.get("content").and_then(|v| v.as_array()) {
                for block in blocks {
                    let is_text = block
                        .get("type")
                        .and_then(|v| v.as_str())
                        .is_some_and(|t| t.eq_ignore_ascii_case("text"));
                    if is_text
                        && let Some(raw) = block.get("text").and_then(|v| v.as_str())
                    {
                        let trimmed = raw.trim();
                        if !trimmed.is_empty() {
                            parts.push(trimmed);
                        }
                    }
                }
            } else if let Some(raw) = item.get("text").and_then(|v| v.as_str()) {
                let trimmed = raw.trim();
                if !trimmed.is_empty() {
                    parts.push(trimmed);
                }
            }
            let joined = parts.join("\n");
            if joined.is_empty() {
                return None;
            }
            if role == VisibleRole::User {
                let cleaned = strip_prompt_wrappers(&joined);
                if cleaned.is_empty() || is_internal_user_text(&cleaned) {
                    return None;
                }
                return Some((VisibleRole::User, cleaned));
            }
            Some((VisibleRole::Assistant, joined))
        }
        "task_complete" => {
            let raw = payload.get("last_agent_message").and_then(|v| v.as_str())?;
            let text = raw.trim();
            if text.is_empty() {
                return None;
            }
            Some((VisibleRole::Assistant, text.to_string()))
        }
        _ => None,
    }
}

fn is_codex_injected_context(text: &str) -> bool {
    text.starts_with('<') || text.starts_with("# AGENTS.md instructions")
}

fn codex_response_item_message(json: &Value) -> Option<(VisibleRole, String)> {
    if json.get("type").and_then(|v| v.as_str()) != Some("response_item") {
        return None;
    }
    let payload = json.get("payload")?;
    if payload.get("type").and_then(|v| v.as_str()) != Some("message") {
        return None;
    }
    let role = payload.get("role").and_then(|v| v.as_str())?;
    let raw_text = extract_text_from_content(payload.get("content"))?;
    match role {
        "user" => {
            let is_explicit_user_text = payload
                .get("internal_chat_message_metadata_passthrough")
                .and_then(|m| m.get("content_item_kinds"))
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .any(|item| item.as_str() == Some("user.text"))
                });
            let is_injected = is_explicit_user_text
                .map(|explicit| !explicit)
                .unwrap_or_else(|| is_codex_injected_context(&raw_text));
            if is_injected || is_internal_user_text(&raw_text) {
                return None;
            }
            let cleaned = strip_prompt_wrappers(&raw_text);
            if cleaned.is_empty() {
                return None;
            }
            Some((VisibleRole::User, cleaned))
        }
        "assistant" => {
            let trimmed = raw_text.trim();
            if trimmed.is_empty() {
                return None;
            }
            Some((VisibleRole::Assistant, trimmed.to_string()))
        }
        _ => None,
    }
}

fn apply_jsonl_line(line: &[u8], delta: &mut TranscriptTailDelta) {
    let kind = quick_type_probe(line);
    if kind == QuickTypeKind::Irrelevant {
        return;
    }
    let Ok(json) = serde_json::from_slice::<Value>(line) else {
        return;
    };

    if kind == QuickTypeKind::ResponseItem {
        if let Some((role, text)) = codex_response_item_message(&json) {
            let ts = parse_timestamp_value(json.get("timestamp")).or_else(|| {
                json.get("payload")
                    .and_then(|p| parse_timestamp_value(p.get("timestamp")))
            });
            match role {
                VisibleRole::User => {
                    delta.push_message(true, text.clone(), ts);
                    delta.last_user_prompt = Some(text);
                    delta.title_updated_after_last_prompt = false;
                }
                VisibleRole::Assistant => {
                    delta.push_message(false, text.clone(), ts);
                    delta.last_assistant_message = Some(text);
                }
            }
        }
        return;
    }

    if kind == QuickTypeKind::EventMessage {
        if let Some(event) = codex_rollout_turn_event_from_json(&json) {
            delta.latest_turn_event = Some(event);
        }
        if let Some((role, text)) = codex_event_message(&json) {
            let ts = parse_timestamp_value(json.get("timestamp")).or_else(|| {
                json.get("payload")
                    .and_then(|p| parse_timestamp_value(p.get("timestamp")))
            });
            match role {
                VisibleRole::User => {
                    delta.push_message(true, text.clone(), ts);
                    delta.last_user_prompt = Some(text);
                    delta.title_updated_after_last_prompt = false;
                }
                VisibleRole::Assistant => {
                    delta.push_message(false, text.clone(), ts);
                    delta.last_assistant_message = Some(text);
                }
            }
        }
        return;
    }

    if kind == QuickTypeKind::TurnEnded {
        if json.get("type").and_then(|v| v.as_str()) == Some("turn_ended") {
            let ts = parse_timestamp_value(json.get("timestamp")).unwrap_or_else(now_epoch_secs);
            delta.latest_turn_event = Some(TurnEvent::completed(ts, false));
        }
        return;
    }

    if kind == QuickTypeKind::AntigravityCanceledStep {
        if let Some(event) = antigravity_interrupted_turn_event(&json) {
            delta.latest_turn_event = Some(event);
        }
        return;
    }

    if kind == QuickTypeKind::CustomTitle {
        if let Some(raw) = json.get("customTitle").and_then(|v| v.as_str()) {
            let title = raw.trim();
            if !title.is_empty() {
                delta.session_title = Some(title.to_string());
                delta.session_title_source = Some("claudeCustomTitle".to_string());
                delta.title_updated_after_last_prompt = true;
            }
        }
        return;
    }

    if kind == QuickTypeKind::AiTitle {
        if delta.session_title_source.as_deref() != Some("claudeCustomTitle")
            && let Some(raw) = json.get("aiTitle").and_then(|v| v.as_str())
        {
            let title = raw.trim();
            if !title.is_empty() {
                delta.session_title = Some(title.to_string());
                delta.session_title_source = Some("claudeAiTitle".to_string());
            }
        }
        return;
    }

    if let Some(record_type) = json.get("type").and_then(|v| v.as_str()) {
        if record_type == "PLANNER_RESPONSE" {
            if let Some(event) = antigravity_interrupted_turn_event(&json) {
                delta.latest_turn_event = Some(event);
            } else if delta
                .latest_turn_event
                .as_ref()
                .is_some_and(|e| e.kind == "completed")
            {
                delta.latest_turn_event = None;
            }
        } else if record_type == "USER_INPUT" {
            if delta
                .latest_turn_event
                .as_ref()
                .is_some_and(|e| e.kind == "completed")
            {
                delta.latest_turn_event = None;
            }
        } else if record_type == "user" {
            let text = claude_user_line_text(&json);
            if is_claude_user_interrupt_text(text.as_deref()) {
                let ts =
                    parse_timestamp_value(json.get("timestamp")).unwrap_or_else(now_epoch_secs);
                delta.latest_turn_event = Some(TurnEvent::completed(ts, true));
                return;
            }
        }
    }

    if json.get("type").is_none()
        && let Some(role) = json.get("role").and_then(|v| v.as_str())
        && (role == "user" || role == "assistant")
        && delta
            .latest_turn_event
            .as_ref()
            .is_some_and(|e| e.kind == "completed")
    {
        // A subsequent Cursor user/assistant line after an earlier `turn_ended`
        // marker in the same scan chunk means a new turn is underway.
        delta.latest_turn_event = None;
    }

    if let Some((role, text)) = visible_message(&json) {
        let ts = parse_timestamp_value(json.get("timestamp"))
            .or_else(|| parse_timestamp_value(json.get("created_at")));
        match role {
            VisibleRole::User => {
                delta.push_message(true, text.clone(), ts);
                delta.last_user_prompt = Some(text);
                delta.title_updated_after_last_prompt = false;
            }
            VisibleRole::Assistant => {
                delta.push_message(false, text.clone(), ts);
                delta.last_assistant_message = Some(text);
            }
        }
    }
}

/// Bounded streaming byte-chunk buffer that splits on `\n` and discards any
/// single line longer than `max_line_bytes`.
#[derive(Debug)]
pub struct JsonlTailBuffer {
    pending_fragment: Vec<u8>,
    discarding_oversized: bool,
    max_line_bytes: usize,
}

impl JsonlTailBuffer {
    pub fn new(max_line_bytes: usize) -> Self {
        Self {
            pending_fragment: Vec::new(),
            discarding_oversized: false,
            max_line_bytes: max_line_bytes.max(1),
        }
    }

    pub fn reset(&mut self) {
        self.pending_fragment = Vec::new();
        self.discarding_oversized = false;
    }

    pub fn pending_len(&self) -> usize {
        self.pending_fragment.len()
    }

    pub fn is_discarding_oversized(&self) -> bool {
        self.discarding_oversized
    }

    pub fn ingest_chunk(&mut self, chunk: &[u8], delta: &mut TranscriptTailDelta) {
        if chunk.is_empty() {
            return;
        }
        let mut index = 0usize;
        let count = chunk.len();

        while index < count {
            if self.discarding_oversized {
                if let Some(rel_nl) = chunk[index..].iter().position(|&b| b == b'\n') {
                    self.discarding_oversized = false;
                    index += rel_nl + 1;
                } else {
                    return;
                }
                continue;
            }

            if let Some(rel_nl) = chunk[index..].iter().position(|&b| b == b'\n') {
                let nl = index + rel_nl;
                let segment = &chunk[index..nl];
                if self.pending_fragment.is_empty() {
                    if !segment.is_empty() && segment.len() <= self.max_line_bytes {
                        apply_jsonl_line(segment, delta);
                    }
                } else {
                    let total_len = self.pending_fragment.len() + segment.len();
                    // Swap out `pending_fragment` so completed lines release heap
                    // capacity immediately instead of pinning peak allocation.
                    let mut line = std::mem::take(&mut self.pending_fragment);
                    if total_len <= self.max_line_bytes {
                        if !segment.is_empty() {
                            line.extend_from_slice(segment);
                        }
                        if !line.is_empty() {
                            apply_jsonl_line(&line, delta);
                        }
                    }
                }
                index = nl + 1;
            } else {
                let remaining = &chunk[index..];
                if self.pending_fragment.len() + remaining.len() > self.max_line_bytes {
                    self.pending_fragment = Vec::new();
                    self.discarding_oversized = true;
                } else {
                    self.pending_fragment.extend_from_slice(remaining);
                }
                return;
            }
        }
    }
}

/// Pure newline-delimited scanner matching `JSONLTailer.scanLines(_:)`.
pub fn scan_jsonl_bytes(bytes: &[u8], max_line_bytes: usize) -> ScanLinesResult {
    let mut delta = TranscriptTailDelta::default();
    let mut line_start = 0usize;
    let limit = max_line_bytes.max(1);

    for (idx, &b) in bytes.iter().enumerate() {
        if b == b'\n' {
            let line = &bytes[line_start..idx];
            if !line.is_empty() && line.len() <= limit {
                apply_jsonl_line(line, &mut delta);
            }
            line_start = idx + 1;
        }
    }

    ScanLinesResult {
        delta,
        trailing_fragment: bytes[line_start..].to_vec(),
    }
}

/// Read the bounded tail of a JSONL transcript file (or `<dir>/events.jsonl`)
/// and scan complete lines via `scan_jsonl_bytes`.
///
/// When the primary tail window contains a long tool-heavy turn that pushed the
/// latest user prompt (or assistant reply) further back in the file, walks
/// backward in bounded chunks (up to 8 MiB) solely to backfill the missing
/// preview fields without disturbing newer tail metadata or turn events.
pub fn scan_jsonl_file_tail(
    path: &Path,
    tail_bytes: u64,
    max_line_bytes: usize,
) -> Option<ScanLinesResult> {
    const BACKFILL_CHUNK_BYTES: u64 = 512 * 1024;
    const MAX_BACKFILL_BYTES: u64 = 8 * 1024 * 1024;

    let target = if path.is_dir() {
        path.join("events.jsonl")
    } else {
        path.to_path_buf()
    };
    let mut file = File::open(&target).ok()?;
    let file_size = file.seek(SeekFrom::End(0)).ok()?;
    if file_size == 0 {
        return Some(ScanLinesResult {
            delta: TranscriptTailDelta::default(),
            trailing_fragment: Vec::new(),
        });
    }
    let read_bytes = tail_bytes.clamp(1, 512 * 1024).min(file_size);
    let offset = file_size - read_bytes;
    file.seek(SeekFrom::Start(offset)).ok()?;
    let mut data = Vec::with_capacity(read_bytes as usize + 1);
    file.read_to_end(&mut data).ok()?;
    let mut primary_complete_start = offset;
    if offset > 0 {
        if let Some(first_nl) = data.iter().position(|&b| b == b'\n') {
            primary_complete_start = offset + (first_nl as u64) + 1;
            data.drain(..=first_nl);
        } else {
            primary_complete_start = file_size;
            data.clear();
        }
    }
    if !data.is_empty() && data.last() != Some(&b'\n') {
        data.push(b'\n');
    }
    let mut result = scan_jsonl_bytes(&data, max_line_bytes);

    if tail_bytes >= 4096
        && primary_complete_start > 0
        && (result.delta.last_user_prompt.is_none() || result.delta.last_assistant_message.is_none())
    {
        let mut window_end = primary_complete_start;
        let mut scanned_extra: u64 = 0;
        let mut chunk_buf = Vec::new();

        while window_end > 0
            && scanned_extra < MAX_BACKFILL_BYTES
            && (result.delta.last_user_prompt.is_none()
                || result.delta.last_assistant_message.is_none())
        {
            let remaining_budget = MAX_BACKFILL_BYTES - scanned_extra;
            let step = BACKFILL_CHUNK_BYTES.min(window_end).min(remaining_budget);
            if step == 0 {
                break;
            }
            let chunk_start = window_end - step;
            if file.seek(SeekFrom::Start(chunk_start)).is_err() {
                break;
            }
            chunk_buf.clear();
            chunk_buf.resize(step as usize, 0);
            if file.read_exact(&mut chunk_buf).is_err() {
                break;
            }
            scanned_extra += step;

            let (slice_start, next_window_end) = if chunk_start > 0 {
                if let Some(first_nl) = chunk_buf.iter().position(|&b| b == b'\n') {
                    (first_nl + 1, chunk_start + (first_nl as u64) + 1)
                } else {
                    // Single line longer than this chunk; continue scanning before it.
                    window_end = chunk_start;
                    continue;
                }
            } else {
                (0, 0)
            };

            if slice_start < chunk_buf.len() {
                let mut scan_slice = chunk_buf[slice_start..].to_vec();
                if scan_slice.last() != Some(&b'\n') {
                    scan_slice.push(b'\n');
                }
                let earlier = scan_jsonl_bytes(&scan_slice, max_line_bytes);
                if result.delta.last_user_prompt.is_none()
                    && earlier.delta.last_user_prompt.is_some()
                {
                    result.delta.last_user_prompt = earlier.delta.last_user_prompt;
                }
                if result.delta.last_assistant_message.is_none()
                    && earlier.delta.last_assistant_message.is_some()
                {
                    result.delta.last_assistant_message = earlier.delta.last_assistant_message;
                }
            }
            if next_window_end >= window_end {
                break;
            }
            window_end = next_window_end;
        }
    }

    Some(result)
}

// MARK: - Stateful File Tailer (for `adeck-daemon` SSE `tail-stream`)

/// Stateful byte-offset JSONL file tailer owned by `adeck-daemon`.
///
/// Tracks inode, byte offset, truncation rewind, Cursor in-place `turn_ended`
/// overwrite rewind, Antigravity live-append mtime lift, and initial EOF
/// lifecycle marker recovery.
pub struct JsonlFileTailer {
    path: PathBuf,
    source: String,
    detects_existing_turn_event: bool,
    file: Option<File>,
    inode: u64,
    offset: u64,
    trailing_turn_ended_offset: Option<u64>,
    buffer: JsonlTailBuffer,
}

impl JsonlFileTailer {
    pub fn attach(
        path: PathBuf,
        source: Option<String>,
        detects_existing_turn_event: bool,
        max_line_bytes: usize,
    ) -> (Self, Option<TranscriptTailDelta>) {
        let normalized_source = source
            .as_deref()
            .map(normalize_turn_source)
            .unwrap_or_default();
        let mut tailer = Self {
            path,
            source: normalized_source,
            detects_existing_turn_event,
            file: None,
            inode: 0,
            offset: 0,
            trailing_turn_ended_offset: None,
            buffer: JsonlTailBuffer::new(max_line_bytes),
        };
        let initial_delta = tailer.open_initial(true);
        (tailer, initial_delta)
    }

    pub fn is_open(&self) -> bool {
        self.file.is_some()
    }

    pub fn offset(&self) -> u64 {
        self.offset
    }

    pub fn has_pending_fragment(&self) -> bool {
        self.buffer.pending_len() > 0 || self.buffer.is_discarding_oversized()
    }

    fn open_initial(&mut self, seek_to_eof: bool) -> Option<TranscriptTailDelta> {
        let file = OpenOptions::new().read(true).open(&self.path).ok()?;
        let (inode, size, _mtime) = file_inode_size_mtime(&self.path)?;
        self.file = Some(file);
        self.inode = inode;
        self.offset = if seek_to_eof { size } else { 0 };
        self.buffer.reset();
        self.trailing_turn_ended_offset = if seek_to_eof {
            self.file
                .as_mut()
                .and_then(|f| trailing_turn_ended_line_start_offset(f, size))
        } else {
            None
        };

        if !seek_to_eof {
            return None;
        }

        // Recover only the latest lifecycle marker at EOF (without replaying
        // chat history) for TraeCLI/Codex, Cursor, and Antigravity interrupts.
        let existing_event = if self.detects_existing_turn_event {
            codex_rollout_latest_turn_event_at_path(&self.path, 1024 * 1024)
        } else if self.source == "cursor" || self.source == "cursor-cli" {
            latest_turn_completion(&self.source, Some(&self.path), None, false).completion
        } else if self.source == "google-antigravity" {
            latest_turn_completion(&self.source, Some(&self.path), None, false)
                .completion
                .filter(|ev| ev.interrupted)
        } else {
            None
        };

        existing_event.map(|ev| TranscriptTailDelta {
            latest_turn_event: Some(ev),
            ..TranscriptTailDelta::default()
        })
    }

    /// Poll/drain any newly appended bytes, handling rotation, inode swap,
    /// truncation, and Cursor in-place `turn_ended` rewrites.
    pub fn poll_delta(&mut self) -> Option<TranscriptTailDelta> {
        let Some((disk_inode, disk_size, disk_mtime)) = file_inode_size_mtime(&self.path) else {
            // File was deleted; close handle so we reopen cleanly when recreated.
            self.file = None;
            self.inode = 0;
            self.offset = 0;
            self.trailing_turn_ended_offset = None;
            self.buffer.reset();
            return None;
        };

        if self.file.is_none() || disk_inode != self.inode {
            // Newly appeared or rotated file: open from offset 0 so lines written
            // into the fresh file are captured immediately.
            self.open_initial(false);
        }

        let file = self.file.as_mut()?;

        if disk_size < self.offset {
            // File truncated in place — rewind to byte 0.
            self.offset = 0;
            self.buffer.reset();
            self.trailing_turn_ended_offset = None;
        } else if let Some(marker_offset) = self.trailing_turn_ended_offset
            && !has_turn_ended_marker(file, marker_offset)
        {
            // Cursor's transcript writer strips trailing `turn_ended` in place
            // when a new turn begins. Rewind to the overwritten marker start.
            self.offset = marker_offset;
            self.buffer.reset();
            self.trailing_turn_ended_offset = None;
        }

        if disk_size == self.offset {
            return None;
        }

        file.seek(SeekFrom::Start(self.offset)).ok()?;
        let mut delta = TranscriptTailDelta::default();
        let mut buf = vec![0u8; STREAM_READ_CHUNK_BYTES];
        loop {
            match file.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    self.offset += n as u64;
                    self.buffer.ingest_chunk(&buf[..n], &mut delta);
                }
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }

        if let Some(ref mut ev) = delta.latest_turn_event
            && ev.kind == "completed"
            && self.source == "google-antigravity"
            && disk_mtime > ev.timestamp_secs
        {
            ev.timestamp_secs = disk_mtime;
        }

        if delta
            .latest_turn_event
            .as_ref()
            .is_some_and(|e| e.kind == "completed")
        {
            self.trailing_turn_ended_offset =
                trailing_turn_ended_line_start_offset(file, self.offset);
        } else if !delta.is_empty() {
            self.trailing_turn_ended_offset = None;
        }

        if delta.is_empty() {
            None
        } else {
            Some(delta)
        }
    }
}

fn has_turn_ended_marker(file: &mut File, offset: u64) -> bool {
    if file.seek(SeekFrom::Start(offset)).is_err() {
        return false;
    }
    let mut buf = [0u8; TURN_ENDED_PREFIX.len()];
    file.read_exact(&mut buf).is_ok() && buf == TURN_ENDED_PREFIX
}

fn trailing_turn_ended_line_start_offset(file: &mut File, file_size: u64) -> Option<u64> {
    if file_size == 0 {
        return None;
    }
    let read_len = file_size.min(256) as usize;
    let start_offset = file_size - read_len as u64;
    file.seek(SeekFrom::Start(start_offset)).ok()?;
    let mut buf = vec![0u8; read_len];
    let n = file.read(&mut buf).ok()?;
    if n == 0 {
        return None;
    }
    let mut end = n;
    while end > 0 && (buf[end - 1] == b'\n' || buf[end - 1] == b'\r') {
        end -= 1;
    }
    if end == 0 {
        return None;
    }
    let mut line_start = end - 1;
    while line_start > 0 && buf[line_start - 1] != b'\n' {
        line_start -= 1;
    }
    if quick_type_probe(&buf[line_start..end]) == QuickTypeKind::TurnEnded {
        Some(start_offset + line_start as u64)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn antigravity_planner_canceled_and_generic_canceled_mark_interrupted() {
        let thinking_canceled = concat!(
            r#"{"step_index":1152,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T09:12:14Z","content":"继续"}"#,
            "\n",
            r#"{"step_index":1153,"source":"MODEL","type":"PLANNER_RESPONSE","status":"CANCELED","created_at":"2026-12-26T09:23:24Z","thinking":"Structuring workspace..."}"#,
            "\n"
        );
        let ev = antigravity_latest_completion(thinking_canceled, None).unwrap();
        assert_eq!(ev.kind, "completed");
        assert!(ev.interrupted);
        assert_eq!(ev.timestamp_secs, parse_iso8601_secs("2026-12-26T09:23:24Z").unwrap());

        // CANCELED PLANNER_RESPONSE with pending tool_calls is still terminal/interrupted.
        let planner_with_tool_canceled = concat!(
            r#"{"step_index":4,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T09:00:00Z","content":"run"}"#,
            "\n",
            r#"{"step_index":5,"type":"PLANNER_RESPONSE","status":"CANCELED","created_at":"2026-12-26T09:00:05Z","tool_calls":[{"name":"run_command"}]}"#,
            "\n"
        );
        let ev2 = antigravity_latest_completion(planner_with_tool_canceled, None).unwrap();
        assert!(ev2.interrupted);

        // GENERIC CANCELED uses `Completed At:` timestamp and marks interrupted.
        let generic_canceled = concat!(
            r#"{"step_index":10,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T07:00:00Z","content":"build"}"#,
            "\n",
            r#"{"step_index":11,"type":"GENERIC","status":"CANCELED","created_at":"2026-12-26T07:27:26Z","content":"Created At: 2026-12-26T15:27:26+08:00\nCompleted At: 2026-12-26T17:10:00+08:00\nStep was canceled"}"#,
            "\n"
        );
        let ev3 = antigravity_latest_completion(generic_canceled, None).unwrap();
        assert!(ev3.interrupted);
        assert_eq!(
            ev3.timestamp_secs,
            parse_iso8601_secs("2026-12-26T17:10:00+08:00").unwrap()
        );
    }

    #[test]
    fn antigravity_generic_error_and_planner_with_tools_are_not_terminal() {
        let generic_error = concat!(
            r#"{"step_index":1,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T09:00:00Z","content":"fix"}"#,
            "\n",
            r#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T09:00:01Z","tool_calls":[{"name":"read_file"}]}"#,
            "\n",
            r#"{"step_index":3,"type":"GENERIC","status":"ERROR","created_at":"2026-12-26T09:00:02Z","content":"file does not exist"}"#,
            "\n"
        );
        assert!(antigravity_latest_completion(generic_error, None).is_none());

        let normal_done = concat!(
            r#"{"step_index":1,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T09:00:00Z","content":"hi"}"#,
            "\n",
            r#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T09:00:05Z","content":"Hello!"}"#,
            "\n"
        );
        let done = antigravity_latest_completion(normal_done, None).unwrap();
        assert_eq!(done.kind, "completed");
        assert!(!done.interrupted);
    }

    #[test]
    fn antigravity_disk_mtime_lifts_whole_second_created_at_without_forging_stale_turn() {
        let tail = concat!(
            r#"{"step_index":1,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T09:23:24Z","content":"go"}"#,
            "\n",
            r#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"CANCELED","created_at":"2026-12-26T09:23:24Z","thinking":"..."}"#,
            "\n"
        );
        let turn_started = parse_iso8601_secs("2026-12-26T09:23:24.450Z").unwrap();
        let canceled_mtime = parse_iso8601_secs("2026-12-26T09:23:34.810Z").unwrap();
        let ev = antigravity_latest_completion(tail, Some(canceled_mtime)).unwrap();
        assert!(ev.interrupted);
        assert!(ev.timestamp_secs >= turn_started);
        assert_eq!(ev.timestamp_secs, canceled_mtime);
    }

    #[test]
    fn scan_jsonl_emits_antigravity_interrupt_without_racing_normal_done() {
        let canceled_bytes = br#"{"step_index":1153,"type":"PLANNER_RESPONSE","status":"CANCELED","created_at":"2026-12-26T09:23:24Z","thinking":"hidden"}
"#;
        let res = scan_jsonl_bytes(canceled_bytes, DEFAULT_MAX_LINE_BYTES);
        assert!(res.delta.last_assistant_message.is_none());
        let ev = res.delta.latest_turn_event.unwrap();
        assert_eq!(ev.kind, "completed");
        assert!(ev.interrupted);

        // Normal DONE PLANNER_RESPONSE surfaces assistant message without emitting
        // a premature `latest_turn_event` that would race ahead of `Stop` hook.
        let done_bytes = br#"{"step_index":1155,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T09:24:00Z","content":"All set!"}
"#;
        let res_done = scan_jsonl_bytes(done_bytes, DEFAULT_MAX_LINE_BYTES);
        assert_eq!(res_done.delta.last_assistant_message.as_deref(), Some("All set!"));
        assert!(res_done.delta.latest_turn_event.is_none());

        // GENERIC CANCELED emits interrupted turn event; GENERIC ERROR is skipped.
        let generic_canceled = br#"{"step_index":17,"type":"GENERIC","status":"CANCELED","created_at":"2026-12-25T14:55:23Z","content":"Created At: 2026-12-25T22:55:23+08:00\nCompleted At: 2026-12-25T22:55:24+08:00\nStep was canceled"}
"#;
        let res_gen = scan_jsonl_bytes(generic_canceled, DEFAULT_MAX_LINE_BYTES);
        assert!(res_gen.delta.latest_turn_event.unwrap().interrupted);

        let generic_err = br#"{"step_index":18,"type":"GENERIC","status":"ERROR","created_at":"2026-12-25T14:55:25Z","content":"nope"}
"#;
        let res_err = scan_jsonl_bytes(generic_err, DEFAULT_MAX_LINE_BYTES);
        assert!(res_err.delta.is_empty());
    }

    #[test]
    fn jsonl_tail_buffer_bounds_pending_fragment_and_recovers() {
        let mut buf = JsonlTailBuffer::new(256);
        let mut delta = TranscriptTailDelta::default();

        buf.ingest_chunk(&vec![b'a'; 200], &mut delta);
        assert_eq!(buf.pending_len(), 200);
        assert!(!buf.is_discarding_oversized());

        buf.ingest_chunk(&vec![b'b'; 100], &mut delta);
        assert_eq!(buf.pending_len(), 0);
        assert!(buf.is_discarding_oversized());

        let recovery = concat!(
            "tail-of-oversized\n",
            r#"{"type":"assistant","message":{"role":"assistant","content":"recovered"}}"#,
            "\n"
        );
        buf.ingest_chunk(recovery.as_bytes(), &mut delta);
        assert!(!buf.is_discarding_oversized());
        assert_eq!(buf.pending_len(), 0);
        assert_eq!(delta.last_assistant_message.as_deref(), Some("recovered"));
    }

    #[test]
    fn file_tailer_recovers_antigravity_interrupt_and_handles_cursor_overwrite() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-turn-state-test-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&tmp);

        // 1. Antigravity attach recovers existing CANCELED turn and live appends.
        let agy_path = tmp.join("agy-transcript.jsonl");
        std::fs::write(
            &agy_path,
            concat!(
                r#"{"step_index":1,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T09:00:00Z","content":"go"}"#,
                "\n",
                r#"{"step_index":2,"type":"PLANNER_RESPONSE","status":"CANCELED","created_at":"2026-12-26T09:00:05Z","thinking":"..."}"#,
                "\n"
            ),
        )
        .unwrap();
        let (mut tailer, initial) = JsonlFileTailer::attach(
            agy_path.clone(),
            Some("google-antigravity".to_string()),
            false,
            DEFAULT_MAX_LINE_BYTES,
        );
        assert!(initial.unwrap().latest_turn_event.unwrap().interrupted);

        // Live append of next turn + cancel.
        let mut f = OpenOptions::new().append(true).open(&agy_path).unwrap();
        writeln!(
            f,
            r#"{{"step_index":3,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T09:01:00Z","content":"next"}}"#
        )
        .unwrap();
        writeln!(
            f,
            r#"{{"step_index":4,"type":"PLANNER_RESPONSE","status":"CANCELED","created_at":"2026-12-26T09:01:01Z","thinking":"aborted"}}"#
        )
        .unwrap();
        drop(f);
        let live = tailer.poll_delta().unwrap();
        assert_eq!(live.last_user_prompt.as_deref(), Some("next"));
        assert!(live.latest_turn_event.unwrap().interrupted);

        // 2. Cursor in-place turn_ended overwrite rewinds cleanly.
        let cursor_path = tmp.join("cursor-transcript.jsonl");
        let prefix = concat!(
            r#"{"role":"user","message":{"content":[{"type":"text","text":"first"}]}}"#,
            "\n",
            r#"{"role":"assistant","message":{"content":[{"type":"text","text":"done"}]}}"#,
            "\n"
        );
        let turn_ended = "{\"type\":\"turn_ended\",\"status\":\"success\"}\n";
        std::fs::write(&cursor_path, format!("{prefix}{turn_ended}")).unwrap();
        let (mut cursor_tailer, c_init) = JsonlFileTailer::attach(
            cursor_path.clone(),
            Some("cursor-cli".to_string()),
            false,
            DEFAULT_MAX_LINE_BYTES,
        );
        assert_eq!(c_init.unwrap().latest_turn_event.unwrap().kind, "completed");

        let rewritten = format!(
            "{prefix}{}\n{}\n",
            r#"{"role":"user","message":{"content":[{"type":"text","text":"<timestamp>Mon</timestamp>\n<user_query>\napply globally\n</user_query>"}]}}"#,
            r#"{"role":"assistant","message":{"content":[{"type":"text","text":"applied"}]}}"#
        );
        let mut cf = OpenOptions::new().write(true).open(&cursor_path).unwrap();
        cf.seek(SeekFrom::Start(0)).unwrap();
        cf.write_all(rewritten.as_bytes()).unwrap();
        cf.set_len(rewritten.len() as u64).unwrap();
        drop(cf);

        let c_live = cursor_tailer.poll_delta().unwrap();
        assert_eq!(c_live.last_user_prompt.as_deref(), Some("apply globally"));
        assert_eq!(c_live.last_assistant_message.as_deref(), Some("applied"));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn codex_rollout_backwards_scan_skips_oversized_line_and_marks_aborted() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-codex-scan-test-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&tmp);
        let path = tmp.join("rollout.jsonl");
        let big = "z".repeat(200_000);
        let content = format!(
            "{}\n{}\n{}\n",
            r#"{"timestamp":"2026-09-06T09:35:49.818Z","type":"event_msg","payload":{"type":"task_started"}}"#,
            format!(r#"{{"type":"response_item","payload":"{big}"}}"#),
            r#"{"type":"history_mutation"}"#
        );
        std::fs::write(&path, content).unwrap();
        let ev = codex_rollout_latest_turn_event_at_path(&path, 1024).unwrap();
        assert_eq!(ev.kind, "started");
        assert!(!ev.interrupted);

        let aborted = r#"{"timestamp":"2026-07-25T14:00:05.000Z","type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}"#;
        let ab_ev = codex_rollout_latest_turn_event(aborted).unwrap();
        assert_eq!(ab_ev.kind, "completed");
        assert!(ab_ev.interrupted);

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn scan_jsonl_preserves_ordered_messages_across_turn_boundary() {
        let chunk = concat!(
            r#"{"type":"assistant","timestamp":"2026-12-26T10:00:01Z","message":{"role":"assistant","content":"A1"}}"#,
            "\n",
            r#"{"type":"user","timestamp":"2026-12-26T10:00:05Z","message":{"role":"user","content":"U2"}}"#,
            "\n",
            r#"{"type":"assistant","timestamp":"2026-12-26T10:00:09Z","message":{"role":"assistant","content":"A2"}}"#,
            "\n"
        );
        let res = scan_jsonl_bytes(chunk.as_bytes(), DEFAULT_MAX_LINE_BYTES);
        assert_eq!(res.delta.last_user_prompt.as_deref(), Some("U2"));
        assert_eq!(res.delta.last_assistant_message.as_deref(), Some("A2"));
        assert_eq!(res.delta.messages.len(), 3);
        assert_eq!(
            res.delta
                .messages
                .iter()
                .map(|m| (m.is_user, m.text.as_str()))
                .collect::<Vec<_>>(),
            vec![(false, "A1"), (true, "U2"), (false, "A2")]
        );
        assert!(res.delta.messages[0].timestamp_secs.is_some());
        assert!(
            res.delta.messages[0].timestamp_secs.unwrap()
                < res.delta.messages[1].timestamp_secs.unwrap()
        );
    }

    #[test]
    fn scan_jsonl_extracts_codex_response_item_and_filters_injected_context() {
        let chunk = concat!(
            r##"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions for repo"}]}}"##,
            "\n",
            r#"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Fix title truncation"}]}}"#,
            "\n",
            r#"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Updated title width constraint."}]}}"#,
            "\n"
        );
        let res = scan_jsonl_bytes(chunk.as_bytes(), DEFAULT_MAX_LINE_BYTES);
        assert_eq!(
            res.delta.last_user_prompt.as_deref(),
            Some("Fix title truncation")
        );
        assert_eq!(
            res.delta.last_assistant_message.as_deref(),
            Some("Updated title width constraint.")
        );
        assert_eq!(res.delta.messages.len(), 2);
    }

    #[test]
    fn scan_jsonl_file_tail_reads_tail_and_skips_partial_first_line() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-tail-scan-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();
        let file = tmp.join("session.jsonl");
        let pad = "x".repeat(400);
        let content = format!(
            "{{\"type\":\"user\",\"message\":{{\"role\":\"user\",\"content\":\"{pad}\"}}}}\n{{\"type\":\"custom-title\",\"customTitle\":\"Renamed Thread\"}}\n"
        );
        std::fs::write(&file, content).unwrap();

        let res = scan_jsonl_file_tail(&file, 128, DEFAULT_MAX_LINE_BYTES).unwrap();
        assert_eq!(res.delta.session_title.as_deref(), Some("Renamed Thread"));
        assert_eq!(
            res.delta.session_title_source.as_deref(),
            Some("claudeCustomTitle")
        );
        assert!(res.delta.title_updated_after_last_prompt);

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn scan_jsonl_file_tail_backfills_last_user_prompt_past_large_tool_tail() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-tail-backfill-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();
        let file = tmp.join("transcript_full.jsonl");

        let mut content = String::new();
        content.push_str(
            "{\"step_index\":1,\"source\":\"USER\",\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"created_at\":\"2026-12-26T10:00:00Z\",\"content\":\"Earlier prompt\"}\n",
        );
        content.push_str(
            "{\"step_index\":2,\"source\":\"USER\",\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"created_at\":\"2026-12-26T10:05:00Z\",\"content\":\"Optimize sidebar project list style\"}\n",
        );
        // Emit >300 KB of tool/system output so USER_INPUT sits well outside a 192 KB tail window.
        let tool_blob = "a".repeat(8_000);
        for idx in 3..48 {
            content.push_str(&format!(
                "{{\"step_index\":{idx},\"source\":\"SYSTEM\",\"type\":\"SYSTEM_MESSAGE\",\"status\":\"DONE\",\"content\":\"{tool_blob}\"}}\n"
            ));
        }
        content.push_str(
            "{\"step_index\":49,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"created_at\":\"2026-12-26T10:06:00Z\",\"content\":\"Updated project list spacing and badge alignment.\"}\n",
        );
        std::fs::write(&file, content).unwrap();

        let res = scan_jsonl_file_tail(&file, 192 * 1024, DEFAULT_MAX_LINE_BYTES).unwrap();
        assert_eq!(
            res.delta.last_user_prompt.as_deref(),
            Some("Optimize sidebar project list style")
        );
        assert_eq!(
            res.delta.last_assistant_message.as_deref(),
            Some("Updated project list spacing and badge alignment.")
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
