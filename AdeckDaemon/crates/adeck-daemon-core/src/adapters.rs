use std::sync::Arc;

use adeck_agent_core::{AgentDescriptor, AgentDriver, AgentRegistry};
use serde::{Deserialize, Serialize};

pub use adeck_agent_core::{
    CoordinatorOutputFormat, DriverCapabilities, DriverProtocol, EMBEDDED_AGENT_MANIFEST_JSON,
    PromptMode, ResumeStyle,
};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CliAdapter {
    pub id: String,
    pub display_name: String,
    pub binaries: Vec<String>,
    pub hook_format: String,
    #[serde(default = "default_true")]
    pub supports_headless: bool,
    #[serde(default = "default_true")]
    pub supports_tmux: bool,
    #[serde(default)]
    pub supports_resume: bool,
    pub runtime_home_env: String,
    /// Non-interactive flags used for headless worker dispatches (excluding `prompt_flag`).
    #[serde(default)]
    pub headless_args: Vec<String>,
    /// Non-interactive flags used for Coordinator turns (defaults to `headless_args` when omitted).
    #[serde(default)]
    pub coordinator_args: Vec<String>,
    /// How the prompt is passed in non-interactive runs.
    #[serde(default)]
    pub prompt_mode: PromptMode,
    /// Optional flag that consumes the prompt as its immediate value in headless mode (e.g. `-p`).
    #[serde(default)]
    pub prompt_flag: Option<String>,
    /// Whether to insert `--` before positional prompts so dash-prefixed prompts are not parsed as flags.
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
    pub coordinator_output_format: CoordinatorOutputFormat,
    #[serde(default)]
    pub protocol: DriverProtocol,
    #[serde(default)]
    pub capabilities: DriverCapabilities,
    /// Optional extra environment variables for user-registered custom ACP agents.
    #[serde(default)]
    pub custom_env: std::collections::BTreeMap<String, String>,
}

impl CliAdapter {
    /// Construct a `CliAdapter` for a user-registered external ACP agent from SQLite.
    pub fn from_custom_acp(cfg: &crate::models::AcpAgentConfig) -> Self {
        Self {
            id: cfg.id.clone(),
            display_name: cfg.display_name.clone(),
            binaries: vec![cfg.command.clone()],
            hook_format: "acp".to_string(),
            supports_headless: true,
            supports_tmux: false,
            supports_resume: true,
            runtime_home_env: cfg.runtime_home_env.clone().unwrap_or_default(),
            headless_args: cfg.args.clone(),
            coordinator_args: cfg.args.clone(),
            prompt_mode: PromptMode::Positional,
            prompt_flag: None,
            prompt_separator: false,
            resume_style: ResumeStyle::default(),
            resume_flag: None,
            model_flag: None,
            permission_bypass_args: Vec::new(),
            coordinator_output_format: CoordinatorOutputFormat::AcpJsonRpc,
            protocol: DriverProtocol::Acp,
            capabilities: DriverCapabilities {
                headless: true,
                tmux: false,
                resume: true,
                streaming_deltas: true,
                tool_activities: true,
                thinking: true,
                usage: false,
                subagent: false,
                transcript_parsing: false,
            },
            custom_env: cfg.env.clone(),
        }
    }

    fn from_descriptor(desc: &AgentDescriptor) -> Self {
        let cli = desc.cli.clone().unwrap_or_default();
        Self {
            id: desc.id.clone(),
            display_name: desc.display_name.clone(),
            binaries: desc.binaries.clone(),
            hook_format: desc.hook_format.clone(),
            supports_headless: desc.capabilities.headless,
            supports_tmux: desc.capabilities.tmux,
            supports_resume: desc.capabilities.resume,
            runtime_home_env: cli.runtime_home_env,
            headless_args: cli.headless_args,
            coordinator_args: cli.coordinator_args,
            prompt_mode: cli.prompt_mode,
            prompt_flag: cli.prompt_flag,
            prompt_separator: cli.prompt_separator,
            resume_style: cli.resume_style,
            resume_flag: cli.resume_flag,
            model_flag: cli.model_flag,
            permission_bypass_args: cli.permission_bypass_args,
            coordinator_output_format: cli.coordinator_output_format,
            protocol: cli.protocol,
            capabilities: desc.capabilities,
            custom_env: std::collections::BTreeMap::new(),
        }
    }
}

fn default_true() -> bool {
    true
}

#[derive(Clone)]
pub struct CliAdapterRegistry {
    registry: AgentRegistry,
    adapters: Vec<CliAdapter>,
}

impl std::fmt::Debug for CliAdapterRegistry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CliAdapterRegistry")
            .field("adapters", &self.adapters)
            .finish()
    }
}

impl CliAdapterRegistry {
    pub fn load_embedded() -> anyhow::Result<Self> {
        let registry = AgentRegistry::load_embedded()?;
        let adapters = registry
            .adeck_daemon_drivers()
            .map(|d| CliAdapter::from_descriptor(d.descriptor()))
            .collect();
        Ok(Self { registry, adapters })
    }

    pub fn agent_registry(&self) -> &AgentRegistry {
        &self.registry
    }

    pub fn all(&self) -> &[CliAdapter] {
        &self.adapters
    }

    pub fn driver(&self, id_or_alias: &str) -> Option<&Arc<dyn AgentDriver>> {
        self.registry.driver(id_or_alias)
    }

    pub fn get(&self, id_or_alias: &str) -> Option<&CliAdapter> {
        let canonical = self.registry.canonical_id(id_or_alias);
        self.adapters.iter().find(|a| a.id == canonical)
    }

    /// Resolve the first available binary on the local host PATH for an adapter.
    pub fn resolve_local_binary(&self, id_or_alias: &str) -> Option<(CliAdapter, String)> {
        let adapter = self.get(id_or_alias)?.clone();
        let found = adapter
            .binaries
            .iter()
            .find(|bin| resolve_command_binary(bin).is_some())
            .cloned()?;
        Some((adapter, found))
    }

    /// Resolve a custom SQLite-registered ACP agent into a runnable `(CliAdapter, binary)` pair.
    pub fn resolve_custom_acp(
        &self,
        cfg: &crate::models::AcpAgentConfig,
    ) -> Option<(CliAdapter, String)> {
        if !cfg.enabled {
            return None;
        }
        let resolved = resolve_command_binary(&cfg.command)?;
        let bin = resolved.to_string_lossy().to_string();
        Some((CliAdapter::from_custom_acp(cfg), bin))
    }

    /// Scan local PATH and return all installed CLI adapter IDs.
    pub fn discover_local_installed(&self) -> Vec<String> {
        self.adapters
            .iter()
            .filter(|a| a.binaries.iter().any(|b| resolve_command_binary(b).is_some()))
            .map(|a| a.id.clone())
            .collect()
    }
}

/// Resolve an executable command name (either an explicit path or a PATH lookup).
pub fn resolve_command_binary(binary: &str) -> Option<std::path::PathBuf> {
    let trimmed = binary.trim();
    if trimmed.is_empty() {
        return None;
    }
    let path = std::path::Path::new(trimmed);
    if path.components().count() > 1 || path.is_absolute() {
        return path.is_file().then(|| path.to_path_buf());
    }
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(trimmed);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embedded_manifest_parses_and_resolves_aliases() {
        let reg = CliAdapterRegistry::load_embedded().expect("manifest must parse");
        assert!(reg.all().len() >= 11);
        assert_eq!(reg.get("CLAUDE_CODE").unwrap().id, "claude");
        assert_eq!(reg.get("codex").unwrap().runtime_home_env, "CODEX_HOME");
        assert_eq!(reg.get("cursor-cli").unwrap().id, "cursor");
        assert_eq!(
            reg.get("cursor").unwrap().coordinator_output_format,
            CoordinatorOutputFormat::CursorStreamJson
        );
        assert_eq!(reg.get("cursor").unwrap().protocol, DriverProtocol::Cursor);
        assert!(reg.get("cursor").unwrap().capabilities.tool_activities);
        assert!(reg.get("cursor").unwrap().capabilities.thinking);
        assert_eq!(reg.get("agy").unwrap().id, "antigravity");
        assert_eq!(reg.get("agy").unwrap().prompt_mode, PromptMode::FlagEquals);
        assert_eq!(reg.get("traex").unwrap().id, "traecli");
        assert_eq!(
            reg.get("traex").unwrap().resume_style,
            ResumeStyle::SubcommandAfterFirst
        );
        assert!(
            reg.get("cursor")
                .unwrap()
                .headless_args
                .contains(&"--trust".to_string())
        );
        assert_eq!(
            reg.get("opencode").unwrap().coordinator_output_format,
            CoordinatorOutputFormat::OpenCodeJsonl
        );
    }

    #[test]
    fn coordinator_output_format_matches_cli_adapters_and_desktop_capabilities() {
        let reg = CliAdapterRegistry::load_embedded().expect("manifest must parse");
        let daemon_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../..")
            .canonicalize()
            .expect("resolve AdeckDaemon workspace root");

        // 1. Parity with AdeckDaemon/assets/cli-adapters.toml (same workspace).
        let adapters_toml_path = daemon_root.join("assets/cli-adapters.toml");
        if adapters_toml_path.is_file() {
            let raw = std::fs::read_to_string(&adapters_toml_path)
                .expect("read cli-adapters.toml");
            let doc: toml::Value = toml::from_str(&raw).expect("parse cli-adapters.toml");
            let entries = doc
                .get("adapters")
                .and_then(|v| v.as_array())
                .expect("cli-adapters.toml must contain [[adapters]]");
            let mut checked = 0usize;
            for entry in entries {
                let Some(id) = entry.get("id").and_then(|v| v.as_str()) else {
                    continue;
                };
                let Some(toml_fmt) = entry
                    .get("coordinator_output_format")
                    .and_then(|v| v.as_str())
                else {
                    continue;
                };
                if let Some(manifest_adapter) = reg.get(id) {
                    assert_eq!(
                        manifest_adapter.coordinator_output_format.as_str(),
                        toml_fmt,
                        "coordinator_output_format drift for agent `{id}` between agent-manifest.json and cli-adapters.toml"
                    );
                    checked += 1;
                }
            }
            assert!(
                checked >= 7,
                "expected at least 7 shared agents in cli-adapters.toml, checked {checked}"
            );
        }

        // 2. Parity with Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json
        //    when running inside the monorepo checkout.
        let manifest = adeck_agent_core::manifest::AgentManifest::load_embedded()
            .expect("embedded manifest must parse");
        let desktop_caps_path = daemon_root
            .join("..")
            .join("Desktop/Mac/Sources/Features/Terminal/AgentCapabilities.json");
        if desktop_caps_path.is_file() {
            let raw = std::fs::read_to_string(&desktop_caps_path)
                .expect("read AgentCapabilities.json");
            let doc: serde_json::Value =
                serde_json::from_str(&raw).expect("parse AgentCapabilities.json");
            let agents = doc
                .get("agents")
                .and_then(|v| v.as_array())
                .expect("AgentCapabilities.json must contain agents array");
            let mut checked = 0usize;
            for agent in agents {
                let Some(id) = agent.get("id").and_then(|v| v.as_str()) else {
                    continue;
                };
                let Some(desktop_fmt) = agent
                    .get("cliContract")
                    .and_then(|c| c.get("coordinatorOutputFormat"))
                    .and_then(|v| v.as_str())
                else {
                    continue;
                };
                if let Some(manifest_adapter) = reg.get(id) {
                    assert_eq!(
                        manifest_adapter.coordinator_output_format.as_str(),
                        desktop_fmt,
                        "coordinatorOutputFormat drift for agent `{id}` between agent-manifest.json and AgentCapabilities.json"
                    );
                    checked += 1;
                }
                if let Some(manifest_desc) = manifest.get(id)
                    && let Some(ref desktop) = manifest_desc.desktop
                    && !desktop.built_in_slash_commands.is_empty()
                {
                    let expected = serde_json::json!(desktop.built_in_slash_commands);
                    assert_eq!(
                        agent.get("builtInSlashCommands"),
                        Some(&expected),
                        "builtInSlashCommands drift for agent `{id}` between agent-manifest.json and AgentCapabilities.json"
                    );
                }
            }
            assert!(
                checked >= 7,
                "expected at least 7 shared agents in AgentCapabilities.json, checked {checked}"
            );
        }
    }
}
