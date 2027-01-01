use serde::{Deserialize, Serialize};
use thiserror::Error;

/// Single canonical agent manifest shared by Rust (AdeckDaemon) and macOS Swift desktop.
pub const EMBEDDED_AGENT_MANIFEST_JSON: &str =
    include_str!("../../../assets/agent-manifest.json");

#[derive(Debug, Error)]
pub enum ManifestError {
    #[error("failed to parse embedded agent manifest JSON: {0}")]
    Parse(#[from] serde_json::Error),
}

/// Explicit capability matrix declared per agent driver and verified by golden contract tests.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct DriverCapabilities {
    #[serde(default)]
    pub headless: bool,
    #[serde(default)]
    pub tmux: bool,
    #[serde(default)]
    pub resume: bool,
    #[serde(default)]
    pub streaming_deltas: bool,
    #[serde(default)]
    pub tool_activities: bool,
    #[serde(default)]
    pub thinking: bool,
    #[serde(default)]
    pub usage: bool,
    #[serde(default)]
    pub subagent: bool,
    #[serde(default)]
    pub transcript_parsing: bool,
}

/// How a CLI agent accepts the prompt in non-interactive (headless/coordinator) runs.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PromptMode {
    /// Trailing positional argument (optionally preceded by `--`).
    #[default]
    Positional,
    /// Separate flag and value tokens (`<prompt_flag> <prompt>`), placed after all other flags.
    Flag,
    /// Single attached token (`<prompt_flag>=<prompt>`), immune to dash-prefixed prompts.
    FlagEquals,
}

/// How a CLI agent accepts a resume session ID in non-interactive runs.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ResumeStyle {
    /// Standard option flag (`<resume_flag> <session_id>`, e.g. `--resume <id>` or `--session <id>`).
    #[default]
    Flag,
    /// Subcommand inserted right after the leading subcommand (`exec resume <id> ...`).
    SubcommandAfterFirst,
}

/// Per-agent wire protocol driver identifier.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DriverProtocol {
    #[default]
    PlainText,
    Claude,
    Cursor,
    Codex,
    Traecli,
    Antigravity,
    Gemini,
    Opencode,
    Acp,
}

/// Structured stdout parser identifier preserved for external API/config compatibility.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CoordinatorOutputFormat {
    #[default]
    PlainText,
    #[serde(alias = "claude_stream_json")]
    ClaudeJson,
    #[serde(alias = "cursor_json")]
    CursorStreamJson,
    CodexJsonl,
    #[serde(alias = "antigravity_stream_json")]
    AntigravityJson,
    GeminiStreamJson,
    #[serde(rename = "opencode_jsonl")]
    OpenCodeJsonl,
    AcpJsonRpc,
}

impl CoordinatorOutputFormat {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::PlainText => "plain_text",
            Self::ClaudeJson => "claude_json",
            Self::CursorStreamJson => "cursor_stream_json",
            Self::CodexJsonl => "codex_jsonl",
            Self::AntigravityJson => "antigravity_json",
            Self::GeminiStreamJson => "gemini_stream_json",
            Self::OpenCodeJsonl => "opencode_jsonl",
            Self::AcpJsonRpc => "acp_json_rpc",
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CliContract {
    #[serde(default)]
    pub runtime_home_env: String,
    #[serde(default)]
    pub headless_args: Vec<String>,
    #[serde(default)]
    pub coordinator_args: Vec<String>,
    #[serde(default)]
    pub prompt_mode: PromptMode,
    #[serde(default)]
    pub prompt_flag: Option<String>,
    #[serde(default)]
    pub prompt_separator: bool,
    #[serde(default)]
    pub resume_style: ResumeStyle,
    #[serde(default)]
    pub resume_flag: Option<String>,
    #[serde(default)]
    pub model_flag: Option<String>,
    #[serde(default)]
    pub permission_bypass_args: Vec<String>,
    #[serde(default)]
    pub protocol: DriverProtocol,
    #[serde(default)]
    pub coordinator_output_format: CoordinatorOutputFormat,
}

/// Built-in slash command advertised by a CLI agent in `agent-manifest.json`
/// and propagated canonically to macOS and iOS composers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SlashCommandSpec {
    pub name: String,
    pub description: String,
    #[serde(default, rename = "insertsSpace")]
    pub inserts_space: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DesktopConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detection: Option<serde_json::Value>,
    #[serde(default)]
    pub adapter: serde_json::Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hooks: Option<serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resources: Option<serde_json::Value>,
    #[serde(
        default,
        rename = "interactiveInput",
        skip_serializing_if = "Option::is_none"
    )]
    pub interactive_input: Option<serde_json::Value>,
    #[serde(
        default,
        rename = "builtInSlashCommands",
        skip_serializing_if = "Vec::is_empty"
    )]
    pub built_in_slash_commands: Vec<SlashCommandSpec>,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentDescriptor {
    pub id: String,
    #[serde(default)]
    pub desktop_id: Option<String>,
    #[serde(default)]
    pub aliases: Vec<String>,
    pub display_name: String,
    #[serde(default)]
    pub desktop_display_name: Option<String>,
    #[serde(default)]
    pub color: Option<String>,
    #[serde(default)]
    pub binaries: Vec<String>,
    #[serde(default)]
    pub hook_format: String,
    #[serde(default = "default_true")]
    pub adeck_daemon_enabled: bool,
    #[serde(default)]
    pub capabilities: DriverCapabilities,
    #[serde(default)]
    pub cli: Option<CliContract>,
    #[serde(default)]
    pub desktop: Option<DesktopConfig>,
}

impl AgentDescriptor {
    pub fn canonical_desktop_id(&self) -> &str {
        self.desktop_id.as_deref().unwrap_or(&self.id)
    }

    pub fn matches_id_or_alias(&self, normalized: &str) -> bool {
        if self.id.eq_ignore_ascii_case(normalized) {
            return true;
        }
        if let Some(ref did) = self.desktop_id
            && did.eq_ignore_ascii_case(normalized)
        {
            return true;
        }
        if self
            .aliases
            .iter()
            .any(|a| a.eq_ignore_ascii_case(normalized))
        {
            return true;
        }
        self.binaries
            .iter()
            .any(|b| b.eq_ignore_ascii_case(normalized))
    }

    /// Exports this agent in the JSON shape consumed by macOS Swift's `AgentCapabilityStore`.
    pub fn to_desktop_capability_json(&self) -> Option<serde_json::Value> {
        let desktop = self.desktop.as_ref()?;
        let mut obj = serde_json::Map::new();
        obj.insert(
            "id".to_string(),
            serde_json::Value::String(self.canonical_desktop_id().to_string()),
        );
        obj.insert(
            "displayName".to_string(),
            serde_json::Value::String(
                self.desktop_display_name
                    .as_deref()
                    .unwrap_or(&self.display_name)
                    .to_string(),
            ),
        );
        if let Some(ref color) = self.color {
            obj.insert(
                "color".to_string(),
                serde_json::Value::String(color.clone()),
            );
        }
        if let Some(ref detection) = desktop.detection {
            obj.insert("detection".to_string(), detection.clone());
        }
        if let Some(ref cli) = self.cli {
            let mut cli_obj = serde_json::Map::new();
            let prompt_mode_str = match cli.prompt_mode {
                PromptMode::Positional => "positional",
                PromptMode::Flag => "flag",
                PromptMode::FlagEquals => "flag_equals",
            };
            cli_obj.insert(
                "promptMode".to_string(),
                serde_json::Value::String(prompt_mode_str.to_string()),
            );
            if let Some(ref pf) = cli.prompt_flag {
                cli_obj.insert("promptFlag".to_string(), serde_json::Value::String(pf.clone()));
            }
            cli_obj.insert(
                "promptSeparator".to_string(),
                serde_json::Value::Bool(cli.prompt_separator),
            );
            if let Some(ref mf) = cli.model_flag {
                cli_obj.insert("modelFlag".to_string(), serde_json::Value::String(mf.clone()));
            }
            if cli.resume_flag.is_some() {
                let rs_str = match cli.resume_style {
                    ResumeStyle::Flag => "flag",
                    ResumeStyle::SubcommandAfterFirst => "subcommand_after_first",
                };
                cli_obj.insert(
                    "resumeStyle".to_string(),
                    serde_json::Value::String(rs_str.to_string()),
                );
            }
            if let Some(ref rf) = cli.resume_flag {
                cli_obj.insert("resumeFlag".to_string(), serde_json::Value::String(rf.clone()));
            }
            if !cli.headless_args.is_empty() {
                cli_obj.insert(
                    "requiredHeadlessFlags".to_string(),
                    serde_json::json!(cli.headless_args),
                );
            }
            cli_obj.insert(
                "coordinatorOutputFormat".to_string(),
                serde_json::Value::String(cli.coordinator_output_format.as_str().to_string()),
            );
            if !cli.runtime_home_env.is_empty() {
                cli_obj.insert(
                    "runtimeHomeEnv".to_string(),
                    serde_json::Value::String(cli.runtime_home_env.clone()),
                );
            }
            obj.insert("cliContract".to_string(), serde_json::Value::Object(cli_obj));
        }

        // Expose explicit capability flags to Swift so both sides share one truth.
        obj.insert(
            "driverCapabilities".to_string(),
            serde_json::json!({
                "headless": self.capabilities.headless,
                "tmux": self.capabilities.tmux,
                "resume": self.capabilities.resume,
                "streamingDeltas": self.capabilities.streaming_deltas,
                "toolActivities": self.capabilities.tool_activities,
                "thinking": self.capabilities.thinking,
                "usage": self.capabilities.usage,
                "subagent": self.capabilities.subagent,
                "transcriptParsing": self.capabilities.transcript_parsing,
            }),
        );

        obj.insert("adapter".to_string(), desktop.adapter.clone());
        if let Some(ref hooks) = desktop.hooks {
            obj.insert("hooks".to_string(), hooks.clone());
        }
        if let Some(ref resources) = desktop.resources {
            obj.insert("resources".to_string(), resources.clone());
        }
        if let Some(ref interactive_input) = desktop.interactive_input {
            obj.insert("interactiveInput".to_string(), interactive_input.clone());
        }
        if !desktop.built_in_slash_commands.is_empty() {
            obj.insert(
                "builtInSlashCommands".to_string(),
                serde_json::json!(desktop.built_in_slash_commands),
            );
        }
        Some(serde_json::Value::Object(obj))
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentManifest {
    pub schema_version: u32,
    pub agents: Vec<AgentDescriptor>,
}

impl AgentManifest {
    pub fn load_embedded() -> Result<Self, ManifestError> {
        Ok(serde_json::from_str(EMBEDDED_AGENT_MANIFEST_JSON)?)
    }

    pub fn get(&self, id_or_alias: &str) -> Option<&AgentDescriptor> {
        let needle = id_or_alias.trim().to_ascii_lowercase();
        if needle.is_empty() {
            return None;
        }
        self.agents
            .iter()
            .find(|a| a.matches_id_or_alias(&needle))
    }

    pub fn adeck_daemon_agents(&self) -> impl Iterator<Item = &AgentDescriptor> {
        self.agents.iter().filter(|a| a.adeck_daemon_enabled)
    }

    pub fn export_desktop_manifest_json(&self) -> String {
        let desktop_agents: Vec<serde_json::Value> = self
            .agents
            .iter()
            .filter_map(AgentDescriptor::to_desktop_capability_json)
            .collect();
        serde_json::json!({ "agents": desktop_agents }).to_string()
    }
}
