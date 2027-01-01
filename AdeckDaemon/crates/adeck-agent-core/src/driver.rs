use std::collections::{HashMap, HashSet};
use std::path::Path;

use crate::ir::{
    ActivityItem, CanonicalEvent, MAX_ACTIVITIES, MAX_ACTIVITY_INPUT_CHARS,
    MAX_ACTIVITY_OUTPUT_CHARS, StreamFinishResult, SubagentEvent, THINKING_ACTIVITY_NAME,
    TokenUsage, TranscriptDocument, UsageTurn,
};
use crate::manifest::{AgentDescriptor, DriverCapabilities};

/// Execution surface for argv construction.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LaunchSurface {
    Coordinator,
    Headless,
    Interactive,
}

/// Request options passed to `AgentDriver::build_argv`.
#[derive(Debug, Clone, Default)]
pub struct ArgvOptions<'a> {
    pub surface: Option<LaunchSurface>,
    pub model: Option<&'a str>,
    pub reasoning_effort: Option<&'a str>,
    pub permission_mode: Option<&'a str>,
    pub resume_session_id: Option<&'a str>,
    pub bypass_permissions: bool,
    pub prompt: &'a str,
}

/// Unified per-agent protocol driver interface implemented independently by each CLI agent.
pub trait AgentDriver: Send + Sync {
    /// Canonical agent ID (e.g., `"claude"`, `"cursor"`, `"codex"`).
    fn id(&self) -> &str;

    /// Static descriptor loaded from the single-source-of-truth manifest.
    fn descriptor(&self) -> &AgentDescriptor;

    /// Explicit capabilities declared by this driver.
    fn capabilities(&self) -> DriverCapabilities {
        self.descriptor().capabilities
    }

    /// Build CLI argument vector (excluding executable name) for coordinator mode.
    fn build_coordinator_argv(
        &self,
        model: Option<&str>,
        resume_session_id: Option<&str>,
        prompt: &str,
    ) -> Vec<String> {
        crate::argv::build_coordinator_argv(self.descriptor(), model, resume_session_id, prompt)
    }

    /// Build full CLI argv (including binary name) for headless or interactive execution.
    fn build_executor_argv(&self, opts: &ArgvOptions<'_>) -> Vec<String> {
        crate::argv::build_executor_argv(self.descriptor(), opts)
    }

    /// Create a fresh stateful streaming stdout decoder for a single non-interactive turn.
    fn create_stream_decoder(&self) -> Box<dyn StreamDecoder>;

    /// Return the on-disk transcript parser for this agent, if supported.
    fn transcript_parser(&self) -> Option<&dyn TranscriptParser> {
        None
    }
}

/// Stateful incremental decoder for real-time headless/coordinator CLI stdout streams.
pub trait StreamDecoder: Send {
    /// Feed a raw stdout chunk (used primarily by plain-text drivers for immediate streaming).
    fn push_chunk(&mut self, chunk: &str) -> Vec<CanonicalEvent>;

    /// Feed a single newline-delimited stdout line (NDJSON / JSONL / plain text).
    fn push_line(&mut self, line: &str) -> Vec<CanonicalEvent>;

    /// Current length in bytes of accumulated assistant reply text.
    fn accumulated_len(&self) -> usize;

    /// Finalize the stream and produce the consolidated turn result.
    fn finish(self: Box<Self>, stderr: &str) -> StreamFinishResult;
}

/// On-disk transcript parser shared by desktop Swift UI and Rust analytics.
pub trait TranscriptParser: Send + Sync {
    /// Parse aggregate token usage from a transcript path (JSONL, JSON, or `db#session_id`).
    fn parse_token_usage(&self, path: &Path) -> Option<TokenUsage>;

    /// Parse timestamped per-turn usage entries from a transcript path.
    fn parse_token_usage_turns(&self, path: &Path, fallback_epoch_secs: f64) -> Vec<UsageTurn>;

    /// Parse canonical conversation messages and metadata from a transcript path.
    fn parse_transcript(&self, path: &Path) -> Option<TranscriptDocument>;
}

/// Deduplicated warning tracker so unknown top-level stream events are surfaced loudly
/// once per turn instead of being silently swallowed or spamming logs.
#[derive(Debug, Default)]
pub struct UnknownEventTracker {
    driver: &'static str,
    seen: HashSet<String>,
    ordered: Vec<String>,
}

impl UnknownEventTracker {
    const MAX_TRACKED: usize = 64;

    pub fn new(driver: &'static str) -> Self {
        Self {
            driver,
            seen: HashSet::new(),
            ordered: Vec::new(),
        }
    }

    pub fn record(&mut self, event_type: &str) {
        let trimmed = event_type.trim();
        if trimmed.is_empty() || self.seen.len() >= Self::MAX_TRACKED {
            return;
        }
        if self.seen.insert(trimmed.to_string()) {
            self.ordered.push(trimmed.to_string());
            tracing::warn!(
                driver = self.driver,
                event_type = trimmed,
                "unrecognized agent stream event type"
            );
        }
    }

    pub fn into_vec(self) -> Vec<String> {
        self.ordered
    }
}

/// Reusable state container for `StreamDecoder` implementations handling bounded activity
/// upserts, deduplicated status updates, usage diff tracking, subagents, and finish fallback.
#[derive(Debug)]
pub struct StreamState {
    pub cli_session_id: Option<String>,
    pub accumulated: String,
    pub raw_stdout: String,
    pub error_message: Option<String>,
    pub last_status: Option<String>,
    pub activities: Vec<ActivityItem>,
    pub activity_indices: HashMap<String, usize>,
    pub next_synthetic_activity_id: usize,
    pub usage: TokenUsage,
    pub subagents: Vec<SubagentEvent>,
    pub unknown_events: UnknownEventTracker,
}

impl StreamState {
    pub fn new(driver: &'static str) -> Self {
        Self {
            cli_session_id: None,
            accumulated: String::new(),
            raw_stdout: String::new(),
            error_message: None,
            last_status: None,
            activities: Vec::new(),
            activity_indices: HashMap::new(),
            next_synthetic_activity_id: 0,
            usage: TokenUsage::default(),
            subagents: Vec::new(),
            unknown_events: UnknownEventTracker::new(driver),
        }
    }

    pub fn record_raw_line(&mut self, line: &str) {
        if !self.raw_stdout.is_empty() {
            self.raw_stdout.push('\n');
        }
        self.raw_stdout.push_str(line);
    }

    pub fn capture_session_id(&mut self, candidate: Option<&str>, out: &mut Vec<CanonicalEvent>) {
        if let Some(sid) = candidate.map(str::trim).filter(|s| !s.is_empty())
            && self.cli_session_id.as_deref() != Some(sid)
        {
            self.cli_session_id = Some(sid.to_string());
            out.push(CanonicalEvent::SessionId {
                session_id: sid.to_string(),
            });
        }
    }

    pub fn append_delta(&mut self, text: &str, out: &mut Vec<CanonicalEvent>) {
        if text.is_empty() {
            return;
        }
        self.accumulated.push_str(text);
        out.push(CanonicalEvent::Delta {
            text: text.to_string(),
        });
    }

    pub fn emit_status(&mut self, status: String, out: &mut Vec<CanonicalEvent>) {
        if status.is_empty() || self.last_status.as_deref() == Some(status.as_str()) {
            return;
        }
        self.last_status = Some(status.clone());
        out.push(CanonicalEvent::Status { status });
    }

    pub fn emit_error(&mut self, msg: String, out: &mut Vec<CanonicalEvent>) {
        let trimmed = msg.trim();
        if trimmed.is_empty() {
            return;
        }
        self.error_message = Some(trimmed.to_string());
        out.push(CanonicalEvent::Error {
            message: trimmed.to_string(),
        });
    }

    pub fn emit_usage_if_changed(&self, prev: &TokenUsage, out: &mut Vec<CanonicalEvent>) {
        if self.usage.has_data() && &self.usage != prev {
            out.push(CanonicalEvent::Usage {
                usage: self.usage.clone(),
            });
        }
    }

    pub fn emit_subagent(&mut self, subagent: SubagentEvent, out: &mut Vec<CanonicalEvent>) {
        if let Some(existing) = self.subagents.iter_mut().find(|s| s.id == subagent.id) {
            if *existing != subagent {
                *existing = subagent.clone();
                out.push(CanonicalEvent::Subagent { subagent });
            }
        } else {
            self.subagents.push(subagent.clone());
            out.push(CanonicalEvent::Subagent { subagent });
        }
    }

    pub fn next_activity_id(&mut self, prefix: &str) -> String {
        self.next_synthetic_activity_id += 1;
        format!("{prefix}-{}", self.next_synthetic_activity_id)
    }

    pub fn upsert_thinking(
        &mut self,
        id: String,
        text: Option<String>,
        status: &str,
        out: &mut Vec<CanonicalEvent>,
    ) {
        let prev_input = self
            .activity_indices
            .get(&id)
            .and_then(|&idx| self.activities.get(idx))
            .map(|a| a.input.clone());
        let before_len = out.len();
        self.upsert_activity(
            id.clone(),
            Some(THINKING_ACTIVITY_NAME),
            text.clone(),
            None,
            status,
            out,
        );
        if out.len() > before_len {
            let resolved_text = text.or(prev_input).unwrap_or_default();
            out.push(CanonicalEvent::Thinking {
                id,
                text: truncate_chars(&resolved_text, MAX_ACTIVITY_INPUT_CHARS),
                status: status.to_string(),
            });
        }
    }

    pub fn upsert_activity(
        &mut self,
        id: String,
        name: Option<&str>,
        input: Option<String>,
        output: Option<String>,
        status: &str,
        out: &mut Vec<CanonicalEvent>,
    ) {
        if let Some(&idx) = self.activity_indices.get(&id) {
            let existing = &mut self.activities[idx];
            let mut changed = false;
            if let Some(n) = name
                && !n.is_empty()
                && existing.name != n
            {
                existing.name = n.to_string();
                changed = true;
            }
            if let Some(inp) = input {
                let bounded = truncate_chars(&inp, MAX_ACTIVITY_INPUT_CHARS);
                if !bounded.is_empty() && existing.input != bounded {
                    existing.input = bounded;
                    changed = true;
                }
            }
            if let Some(out_text) = output {
                let bounded = truncate_chars(&out_text, MAX_ACTIVITY_OUTPUT_CHARS);
                if existing.output.as_deref() != Some(bounded.as_str()) {
                    existing.output = Some(bounded);
                    changed = true;
                }
            }
            if existing.status != status {
                existing.status = status.to_string();
                changed = true;
            }
            if changed {
                out.push(CanonicalEvent::Activity {
                    activity: existing.clone(),
                });
            }
            return;
        }

        if self.activities.len() >= MAX_ACTIVITIES {
            return;
        }
        let Some(tool_name) = name.filter(|s| !s.is_empty()) else {
            return;
        };
        let activity = ActivityItem {
            id: id.clone(),
            name: tool_name.to_string(),
            input: input
                .map(|s| truncate_chars(&s, MAX_ACTIVITY_INPUT_CHARS))
                .unwrap_or_default(),
            output: output.map(|s| truncate_chars(&s, MAX_ACTIVITY_OUTPUT_CHARS)),
            status: status.to_string(),
        };
        let idx = self.activities.len();
        self.activities.push(activity.clone());
        self.activity_indices.insert(id, idx);
        out.push(CanonicalEvent::Activity { activity });
    }

    pub fn finish(mut self, stderr: &str) -> StreamFinishResult {
        let fallback_status = if self.error_message.is_some() {
            "failed"
        } else {
            "completed"
        };
        for act in &mut self.activities {
            if act.status == "running" {
                act.status = fallback_status.to_string();
            }
        }
        let usage = if self.usage.has_data() {
            Some(self.usage)
        } else {
            None
        };
        let reply = if !self.accumulated.trim().is_empty() {
            self.accumulated.trim().to_string()
        } else if let Some(err) = self.error_message {
            format!("Coordinator CLI exited with error:\n{err}")
        } else if !self.raw_stdout.trim().is_empty() {
            self.raw_stdout.trim().to_string()
        } else if !stderr.trim().is_empty() {
            format!("Coordinator CLI exited with error:\n{}", stderr.trim())
        } else {
            "(empty response from coordinator CLI)".to_string()
        };

        StreamFinishResult {
            reply,
            cli_session_id: self.cli_session_id,
            activities: self.activities,
            usage,
            subagents: self.subagents,
            unknown_event_types: self.unknown_events.into_vec(),
        }
    }
}

pub fn truncate_chars(text: &str, max_chars: usize) -> String {
    let mut iter = text.chars();
    let prefix: String = iter.by_ref().take(max_chars).collect();
    if iter.next().is_some() {
        format!("{prefix}…")
    } else {
        prefix
    }
}

pub fn json_value_to_compact_string(val: &serde_json::Value, max_chars: usize) -> String {
    let raw = match val {
        serde_json::Value::Null => String::new(),
        serde_json::Value::String(s) => s.clone(),
        serde_json::Value::Array(items) => {
            let mut parts = Vec::new();
            for item in items {
                if let Some(s) = item.as_str() {
                    parts.push(s.to_string());
                } else if let Some(t) = item.get("text").and_then(|v| v.as_str()) {
                    parts.push(t.to_string());
                } else if let Ok(s) = serde_json::to_string(item) {
                    parts.push(s);
                }
            }
            parts.join("\n")
        }
        other => serde_json::to_string_pretty(other).unwrap_or_default(),
    };
    truncate_chars(raw.trim(), max_chars)
}

/// Parses an ISO-8601 string or Unix epoch (seconds/milliseconds) into Unix epoch seconds.
pub fn parse_timestamp_secs(val: Option<&serde_json::Value>) -> Option<f64> {
    let val = val?;
    if let Some(s) = val.as_str().map(str::trim).filter(|s| !s.is_empty())
        && let Ok(dt) = chrono::DateTime::parse_from_rfc3339(s)
    {
        return Some(dt.timestamp() as f64 + f64::from(dt.timestamp_subsec_nanos()) / 1e9);
    }
    if let Some(n) = val.as_f64() {
        if n > 1_000_000_000_000.0 {
            return Some(n / 1000.0);
        }
        if n > 1_000_000_000.0 {
            return Some(n);
        }
    }
    None
}

pub fn json_u64(obj: &serde_json::Value, keys: &[&str]) -> Option<u64> {
    for &key in keys {
        if let Some(v) = obj.get(key) {
            if let Some(u) = v.as_u64() {
                return Some(u);
            }
            if let Some(i) = v.as_i64()
                && i >= 0
            {
                return Some(i as u64);
            }
            if let Some(f) = v.as_f64()
                && f >= 0.0
            {
                return Some(f as u64);
            }
        }
    }
    None
}

pub fn json_non_empty_str<'a>(obj: &'a serde_json::Value, keys: &[&str]) -> Option<&'a str> {
    for &key in keys {
        if let Some(s) = obj.get(key).and_then(|v| v.as_str()) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return Some(trimmed);
            }
        }
    }
    None
}
