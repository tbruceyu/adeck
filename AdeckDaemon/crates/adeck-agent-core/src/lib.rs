pub mod argv;
pub mod checklist;
pub mod cursor_store;
pub mod diffs;
pub mod driver;
pub mod drivers;
pub mod ffi;
pub mod incremental;
pub mod ir;
pub mod launch_flags;
pub mod manifest;
pub mod process_argv;
pub mod project_catalog;
pub mod prompt_helpers;
pub mod question;
pub mod search;
pub mod session_detail;
pub mod session_store;
pub mod side_chat;
pub mod subagents;
pub mod tools;
pub mod transcript_paths;
pub mod transcript_signals;
pub mod turn_state;

pub use driver::{AgentDriver, ArgvOptions, LaunchSurface, StreamDecoder, TranscriptParser};
pub use drivers::AgentRegistry;
pub use ir::{
    ActivityItem, CanonicalEvent, MAX_ACTIVITIES, MAX_ACTIVITY_INPUT_CHARS,
    MAX_ACTIVITY_OUTPUT_CHARS, StreamFinishResult, SubagentEvent, THINKING_ACTIVITY_NAME,
    TokenUsage, TranscriptDocument, TranscriptMessage, UsageTurn,
};
pub use manifest::{
    AgentDescriptor, AgentManifest, CliContract, CoordinatorOutputFormat, DriverCapabilities,
    DriverProtocol, EMBEDDED_AGENT_MANIFEST_JSON, ManifestError, PromptMode, ResumeStyle,
};
