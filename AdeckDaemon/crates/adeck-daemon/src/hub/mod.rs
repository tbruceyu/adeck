pub mod apply;
pub mod discovery;
pub mod health;
pub mod routes;
#[cfg(test)]
mod tests;
pub mod whitelist;

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use adeck_daemon_core::{HubAgentId, StateStore};
use adeck_daemon_runtime::EventBus;
use sha2::{Digest, Sha256};

/// Default filenames and directories always ignored when scanning or packaging
/// Skills and Rules so local virtualenvs, git metadata, and `.env` files never
/// leak into managed stores or sync payloads.
pub const DEFAULT_IGNORED_NAMES: &[&str] = &[
    ".git",
    ".venv",
    "venv",
    "node_modules",
    "__pycache__",
    ".DS_Store",
    ".env",
    "Thumbs.db",
];

/// Maximum size for a single non-media asset file inside a Skill/Rule package (2 MiB).
pub const MAX_ASSET_FILE_BYTES: u64 = 2 * 1024 * 1024;

/// Maximum number of rolling local pre-write snapshots retained on disk.
pub const MAX_RETAINED_SNAPSHOTS: usize = 20;

const SECRET_KEY_NAMES: &[&str] = &[
    "api_key",
    "apikey",
    "token",
    "bot_token",
    "access_token",
    "refresh_token",
    "secret",
    "app_secret",
    "client_secret",
    "private_key",
    "password",
    "authorization",
];

/// Open-source local management engine for Adeck Hub (7-CLI health & hooks,
/// read-only asset discovery, canonical store & per-Agent distribution matrix,
/// lossless CLI config patching, Transcript whitelist, and rolling snapshots).
pub struct HubManager {
    pub data_dir: PathBuf,
    pub home_dir: PathBuf,
    pub store: Arc<StateStore>,
    pub events: EventBus,
}

impl HubManager {
    pub fn new(data_dir: PathBuf, store: Arc<StateStore>, events: EventBus) -> Self {
        let home_dir = dirs_home_dir();
        Self {
            data_dir,
            home_dir,
            store,
            events,
        }
    }

    pub fn with_home_dir(
        data_dir: PathBuf,
        home_dir: PathBuf,
        store: Arc<StateStore>,
        events: EventBus,
    ) -> Self {
        Self {
            data_dir,
            home_dir,
            store,
            events,
        }
    }

    pub fn hub_root(&self) -> PathBuf {
        self.data_dir.join("hub")
    }

    pub fn canonical_skills_dir(&self) -> PathBuf {
        self.hub_root().join("skills")
    }

    pub fn canonical_rules_dir(&self) -> PathBuf {
        self.hub_root().join("rules")
    }

    pub fn canonical_commands_dir(&self) -> PathBuf {
        self.hub_root().join("commands")
    }

    pub fn snapshots_dir(&self) -> PathBuf {
        self.hub_root().join("snapshots")
    }

    /// Native Skills directory for each of the 7 primary CLI Agents.
    pub fn native_skills_dir(&self, agent: HubAgentId) -> PathBuf {
        match agent {
            HubAgentId::Claude => self.home_dir.join(".claude/skills"),
            HubAgentId::Codex => self.home_dir.join(".codex/skills"),
            HubAgentId::Cursor => self.home_dir.join(".cursor/skills"),
            HubAgentId::TraeCli => self.home_dir.join(".trae/skills"),
            HubAgentId::Agy => self.home_dir.join(".gemini/skills"),
            HubAgentId::Gemini => self.home_dir.join(".gemini/skills"),
            HubAgentId::OpenCode => self.home_dir.join(".config/opencode/skills"),
        }
    }

    /// Native Rules file or directory for each of the 7 primary CLI Agents.
    pub fn native_rules_path(&self, agent: HubAgentId) -> PathBuf {
        match agent {
            HubAgentId::Claude => self.home_dir.join(".claude/CLAUDE.md"),
            HubAgentId::Codex => self.home_dir.join(".codex/AGENTS.md"),
            HubAgentId::Cursor => self.home_dir.join(".cursor/rules"),
            HubAgentId::TraeCli => self.home_dir.join(".trae/rules"),
            HubAgentId::Agy => self.home_dir.join(".gemini/GEMINI.md"),
            HubAgentId::Gemini => self.home_dir.join(".gemini/GEMINI.md"),
            HubAgentId::OpenCode => self.home_dir.join(".config/opencode/AGENTS.md"),
        }
    }

    /// Native Slash Commands directory for each CLI Agent.
    pub fn native_commands_dir(&self, agent: HubAgentId) -> PathBuf {
        match agent {
            HubAgentId::Claude => self.home_dir.join(".claude/commands"),
            HubAgentId::Codex => self.home_dir.join(".codex/prompts"),
            HubAgentId::Cursor => self.home_dir.join(".cursor/commands"),
            HubAgentId::TraeCli => self.home_dir.join(".trae/commands"),
            HubAgentId::Agy => self.home_dir.join(".gemini/commands"),
            HubAgentId::Gemini => self.home_dir.join(".gemini/commands"),
            HubAgentId::OpenCode => self.home_dir.join(".config/opencode/commands"),
        }
    }

    /// Native MCP configuration file path for each CLI Agent.
    pub fn native_mcp_config_path(&self, agent: HubAgentId) -> PathBuf {
        match agent {
            HubAgentId::Claude => self.home_dir.join(".claude.json"),
            HubAgentId::Codex => self.home_dir.join(".codex/config.toml"),
            HubAgentId::Cursor => self.home_dir.join(".cursor/mcp.json"),
            HubAgentId::TraeCli => self.home_dir.join(".trae/mcp.json"),
            HubAgentId::Agy => self.home_dir.join(".gemini/settings.json"),
            HubAgentId::Gemini => self.home_dir.join(".gemini/settings.json"),
            HubAgentId::OpenCode => self.home_dir.join(".config/opencode/opencode.json"),
        }
    }

    /// Native primary settings/configuration file for each CLI Agent.
    pub fn native_settings_path(&self, agent: HubAgentId) -> PathBuf {
        match agent {
            HubAgentId::Claude => self.home_dir.join(".claude/settings.json"),
            HubAgentId::Codex => self.home_dir.join(".codex/config.toml"),
            HubAgentId::Cursor => self.home_dir.join(".cursor/cli-config.json"),
            HubAgentId::TraeCli => self.home_dir.join(".trae/traecli.toml"),
            HubAgentId::Agy => self.home_dir.join(".gemini/antigravity-cli/settings.json"),
            HubAgentId::Gemini => self.home_dir.join(".gemini/settings.json"),
            HubAgentId::OpenCode => self.home_dir.join(".config/opencode/opencode.json"),
        }
    }

    /// Shared compatibility skills directory (`~/.agents/skills`).
    pub fn shared_agents_skills_dir(&self) -> PathBuf {
        self.home_dir.join(".agents/skills")
    }

    /// Paths owned by built-in plugins/caches that must never be adopted or synced.
    pub fn is_excluded_cache_path(&self, path: &Path) -> bool {
        let s = path.to_string_lossy();
        s.contains("/.cursor/skills-cursor")
            || s.contains("/.claude/plugins/cache")
            || s.contains("/.codex/plugins/cache")
    }

    /// Replaces the current user's `$HOME` prefix with portable `${HOME}` token.
    pub fn normalize_home_placeholder(&self, input: &str) -> String {
        let home = self.home_dir.to_string_lossy();
        if home.is_empty() || home == "/" {
            return input.to_string();
        }
        input.replace(home.as_ref(), "${HOME}")
    }

    /// Expands portable `${HOME}` token back to the target machine's `$HOME`.
    pub fn expand_home_placeholder(&self, input: &str) -> String {
        let home = self.home_dir.to_string_lossy();
        input.replace("${HOME}", home.as_ref())
    }
}

pub fn dirs_home_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

pub fn should_ignore_name(name: &str) -> bool {
    if DEFAULT_IGNORED_NAMES.contains(&name) {
        return true;
    }
    if name.starts_with(".env.") || name.ends_with(".pyc") {
        return true;
    }
    false
}

pub fn sha256_bytes(data: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(data);
    hex::encode(hasher.finalize())
}

pub fn sha256_json(value: &serde_json::Value) -> String {
    let serialized = serde_json::to_vec(value).unwrap_or_default();
    sha256_bytes(&serialized)
}

/// Scans any string for `${secret:<name>}` placeholders and returns sorted unique names.
pub fn extract_secret_placeholders_from_str(input: &str) -> Vec<String> {
    let mut found = BTreeSet::new();
    let mut rest = input;
    while let Some(start) = rest.find("${secret:") {
        let after = &rest[start + "${secret:".len()..];
        if let Some(end) = after.find('}') {
            let name = after[..end].trim();
            if !name.is_empty() {
                found.insert(name.to_string());
            }
            rest = &after[end + 1..];
        } else {
            break;
        }
    }
    found.into_iter().collect()
}

/// Recursively redacts sensitive credential fields into `${secret:<KEY>}` placeholders
/// and collects every placeholder name found across the payload.
pub fn redact_payload_to_placeholders(
    value: &serde_json::Value,
    prefix: &str,
) -> (serde_json::Value, Vec<String>) {
    let mut placeholders = BTreeSet::new();
    let cleaned = redact_recursive(value, prefix, &mut placeholders);
    (cleaned, placeholders.into_iter().collect())
}

fn is_secret_key(key: &str) -> bool {
    let lower = key.trim().to_ascii_lowercase();
    SECRET_KEY_NAMES.contains(&lower.as_str())
        || lower.ends_with("_token")
        || lower.ends_with("_secret")
        || lower.ends_with("_api_key")
        || lower.ends_with("_password")
}

fn redact_recursive(
    value: &serde_json::Value,
    prefix: &str,
    placeholders: &mut BTreeSet<String>,
) -> serde_json::Value {
    match value {
        serde_json::Value::Object(map) => {
            let mut out = serde_json::Map::new();
            for (k, v) in map {
                if is_secret_key(k) {
                    if let Some(s) = v.as_str() {
                        let existing = extract_secret_placeholders_from_str(s);
                        if !existing.is_empty() {
                            for name in existing {
                                placeholders.insert(name);
                            }
                            out.insert(k.clone(), v.clone());
                        } else if !s.trim().is_empty() && s.trim() != "<redacted>" {
                            let placeholder_name = format!(
                                "{}_{}",
                                sanitize_secret_segment(prefix),
                                sanitize_secret_segment(k)
                            );
                            placeholders.insert(placeholder_name.clone());
                            out.insert(
                                k.clone(),
                                serde_json::Value::String(format!("${{secret:{placeholder_name}}}")),
                            );
                        } else {
                            out.insert(k.clone(), v.clone());
                        }
                    } else {
                        out.insert(k.clone(), v.clone());
                    }
                } else {
                    let next_prefix = if prefix.is_empty() {
                        k.clone()
                    } else {
                        format!("{prefix}_{k}")
                    };
                    out.insert(k.clone(), redact_recursive(v, &next_prefix, placeholders));
                }
            }
            serde_json::Value::Object(out)
        }
        serde_json::Value::Array(arr) => serde_json::Value::Array(
            arr.iter()
                .map(|item| redact_recursive(item, prefix, placeholders))
                .collect(),
        ),
        serde_json::Value::String(s) => {
            for name in extract_secret_placeholders_from_str(s) {
                placeholders.insert(name);
            }
            value.clone()
        }
        _ => value.clone(),
    }
}

fn sanitize_secret_segment(raw: &str) -> String {
    let mut out = String::new();
    for ch in raw.chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_uppercase());
        } else if !out.ends_with('_') {
            out.push('_');
        }
    }
    out.trim_matches('_').to_string()
}

/// Translates portable `${VAR}` environment references into each target CLI's
/// native MCP syntax (`${env:VAR}` for Cursor, `{env:VAR}` for OpenCode,
/// `${VAR}` for Claude/Codex/Gemini/TraeCli/Agy).
pub fn translate_env_syntax_for_agent(agent: HubAgentId, input: &str) -> String {
    match agent {
        HubAgentId::Cursor => rewrite_env_vars(input, "${env:", "}"),
        HubAgentId::OpenCode => rewrite_env_vars(input, "{env:", "}"),
        _ => input.to_string(),
    }
}

fn rewrite_env_vars(input: &str, open: &str, close: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(idx) = rest.find("${") {
        out.push_str(&rest[..idx]);
        let after = &rest[idx + 2..];
        if let Some(end) = after.find('}') {
            let var = &after[..end];
            let is_plain_env = !var.is_empty()
                && !var.contains(':')
                && var
                    .chars()
                    .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_');
            if is_plain_env {
                out.push_str(open);
                out.push_str(var);
                out.push_str(close);
            } else {
                out.push_str("${");
                out.push_str(var);
                out.push('}');
            }
            rest = &after[end + 1..];
        } else {
            out.push_str("${");
            rest = after;
            break;
        }
    }
    out.push_str(rest);
    out
}
