use serde::{Deserialize, Serialize};

pub const MAX_ACTIVITIES: usize = 60;
pub const MAX_ACTIVITY_INPUT_CHARS: usize = 8_192;
pub const MAX_ACTIVITY_OUTPUT_CHARS: usize = 12_288;
pub const THINKING_STREAM_EMIT_STRIDE_CHARS: usize = 256;
pub const THINKING_ACTIVITY_NAME: &str = "__thinking__";

/// Compact structured tool-call or thinking step emitted during an agent turn.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ActivityItem {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub input: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output: Option<String>,
    pub status: String,
}

impl ActivityItem {
    pub fn is_thinking(&self) -> bool {
        self.name.eq_ignore_ascii_case(THINKING_ACTIVITY_NAME)
            || self.name.eq_ignore_ascii_case("thinking")
            || self.name.eq_ignore_ascii_case("reasoning")
    }
}

/// Structured token and context-window usage captured from live streams or on-disk transcripts.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct TokenUsage {
    #[serde(default)]
    pub input_tokens: u64,
    #[serde(default)]
    pub output_tokens: u64,
    #[serde(default)]
    pub cached_input_tokens: u64,
    #[serde(default)]
    pub cache_write_tokens: u64,
    #[serde(default)]
    pub reasoning_tokens: u64,
    #[serde(default)]
    pub last_turn_input_tokens: u64,
    #[serde(default)]
    pub last_turn_cached_input_tokens: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_window: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default)]
    pub call_count: u64,
    #[serde(default)]
    pub reports_cache: bool,
}

impl TokenUsage {
    pub fn has_data(&self) -> bool {
        self.input_tokens > 0
            || self.output_tokens > 0
            || self.last_turn_input_tokens > 0
            || self.cached_input_tokens > 0
            || self.cache_write_tokens > 0
            || self.reasoning_tokens > 0
    }
}

/// Timestamped per-turn usage row for multi-day and multi-model dashboards.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct UsageTurn {
    pub timestamp_secs: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub call_count: u64,
    pub reports_cache: bool,
}

impl UsageTurn {
    pub fn total_tokens(&self) -> u64 {
        self.input_tokens.saturating_add(self.output_tokens)
    }
}

/// Structured subagent lifecycle event emitted when an agent delegates to a child agent.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SubagentEvent {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    pub status: String,
}

/// Canonical IR event emitted incrementally by every `StreamDecoder`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum CanonicalEvent {
    SessionId {
        session_id: String,
    },
    Delta {
        text: String,
    },
    Thinking {
        id: String,
        text: String,
        status: String,
    },
    Activity {
        activity: ActivityItem,
    },
    Status {
        status: String,
    },
    Usage {
        usage: TokenUsage,
    },
    Subagent {
        subagent: SubagentEvent,
    },
    AvailableTools {
        tools: Vec<String>,
    },
    Error {
        message: String,
    },
}

/// Finalized result returned when a `StreamDecoder` finishes reading stdout/stderr.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct StreamFinishResult {
    pub reply: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cli_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub activities: Vec<ActivityItem>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<TokenUsage>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub subagents: Vec<SubagentEvent>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub unknown_event_types: Vec<String>,
}

/// Canonical user media attachment (image or video) extracted from an on-disk transcript.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TranscriptAttachment {
    /// 1-based display ordinal within the user message.
    pub ordinal: u32,
    /// `"file"` (local filesystem path) or `"embedded"` (inline base64 image).
    pub kind: String,
    /// `"image"` or `"video"`.
    pub media_kind: String,
    /// Standardized local filesystem path when `kind == "file"`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    /// MIME type when known (e.g. `"image/png"`, `"video/mp4"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mime_type: Option<String>,
    /// Base64 data payload when `kind == "embedded"`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data_base64: Option<String>,
}

/// Canonical per-turn timing telemetry extracted from transcripts (Codex / TraeCLI).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TurnTiming {
    pub turn_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub started_at_secs: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_at_secs: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_secs: Option<f64>,
}

/// Canonical message extracted from an on-disk transcript file.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TranscriptMessage {
    pub id: String,
    pub role: String,
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp_secs: Option<f64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub attachments: Vec<TranscriptAttachment>,
}

/// Canonical parsed on-disk transcript document shared across Rust and Swift.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct TranscriptDocument {
    pub agent_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub messages: Vec<TranscriptMessage>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<TokenUsage>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub turn_timings: Vec<TurnTiming>,
}
