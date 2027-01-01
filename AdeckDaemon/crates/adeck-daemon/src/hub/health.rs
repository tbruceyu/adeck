use std::path::{Path, PathBuf};
use std::process::Command;

use adeck_daemon_core::{
    HubAgentHealthReport, HubAgentId, HubConfigAnomaly, HubDiscoveryState, HubHooksStatus,
};

use super::HubManager;

impl HubManager {
    /// Runs health diagnostics across all 7 primary CLI Agents:
    /// binary detection, version lookup, Adeck hooks presence, config syntax
    /// validation, broken symlink checks, and managed/unmanaged skill counts.
    pub fn check_agents_health(&self) -> Vec<HubAgentHealthReport> {
        let discovered = self.discover_local_assets();
        HubAgentId::ALL
            .iter()
            .map(|&agent| self.check_single_agent_health(agent, &discovered))
            .collect()
    }

    fn check_single_agent_health(
        &self,
        agent: HubAgentId,
        discovered: &[adeck_daemon_core::HubDiscoveredAsset],
    ) -> HubAgentHealthReport {
        let binary_candidates = binary_names_for_agent(agent);
        let binary_path = binary_candidates
            .iter()
            .find_map(|name| resolve_binary_in_path(name));
        let installed = binary_path.is_some();
        let version = binary_path
            .as_deref()
            .and_then(|bin| probe_binary_version(bin));

        let config_path = self.native_settings_path(agent);
        let mut anomalies = Vec::new();
        let config_valid = validate_config_file(&config_path, &mut anomalies);
        let hooks_status = detect_hooks_status(agent, &self.home_dir, &config_path, &mut anomalies);

        // Scan native skills directory for broken symlinks.
        let skills_dir = self.native_skills_dir(agent);
        check_broken_symlinks(&skills_dir, &mut anomalies);

        let agent_key = agent.as_str();
        let mut managed_skill_count = 0usize;
        let mut unmanaged_skill_count = 0usize;
        for item in discovered {
            if item.agent == agent_key && item.kind == adeck_daemon_core::HubAssetKind::Skill {
                match item.discovery_state {
                    HubDiscoveryState::Managed => managed_skill_count += 1,
                    HubDiscoveryState::UnmanagedLocal | HubDiscoveryState::ExternalSymlink => {
                        unmanaged_skill_count += 1
                    }
                }
            }
        }

        HubAgentHealthReport {
            agent: agent_key.to_string(),
            display_name: agent.display_name().to_string(),
            installed,
            binary_path: binary_path.map(|p| p.to_string_lossy().to_string()),
            version,
            hooks_status,
            config_path: Some(config_path.to_string_lossy().to_string()),
            config_valid,
            anomalies,
            managed_skill_count,
            unmanaged_skill_count,
        }
    }

    /// Attempts to repair Adeck hooks for a specific CLI Agent by invoking
    /// `adeck +ctl hooks repair` when available, or verifying native hook wiring.
    pub fn repair_agent_hooks(&self, agent: HubAgentId) -> anyhow::Result<HubAgentHealthReport> {
        // Prefer invoking the local `adeck` CLI hook installer when available.
        if let Some(adeck_bin) = resolve_binary_in_path("adeck") {
            let _ = Command::new(adeck_bin)
                .args(["+ctl", "hooks", "repair", "--agent", agent.as_str()])
                .output();
        }
        let discovered = self.discover_local_assets();
        Ok(self.check_single_agent_health(agent, &discovered))
    }
}

fn binary_names_for_agent(agent: HubAgentId) -> &'static [&'static str] {
    match agent {
        HubAgentId::Claude => &["claude"],
        HubAgentId::Codex => &["codex"],
        HubAgentId::Cursor => &["cursor-agent", "agent"],
        HubAgentId::TraeCli => &["traecli", "trae-cli", "coco"],
        HubAgentId::Agy => &["agy"],
        HubAgentId::Gemini => &["gemini"],
        HubAgentId::OpenCode => &["opencode"],
    }
}

fn resolve_binary_in_path(name: &str) -> Option<PathBuf> {
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(name);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    // Also check common user-local install prefixes on macOS/Linux.
    if let Some(home) = std::env::var_os("HOME") {
        let home = PathBuf::from(home);
        for rel in [
            ".local/bin",
            ".cargo/bin",
            ".npm-global/bin",
            ".bun/bin",
            ".opencode/bin",
        ] {
            let candidate = home.join(rel).join(name);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    None
}

fn probe_binary_version(binary: &Path) -> Option<String> {
    let output = Command::new(binary).arg("--version").output().ok()?;
    let raw = if output.status.success() {
        String::from_utf8_lossy(&output.stdout).to_string()
    } else {
        String::from_utf8_lossy(&output.stderr).to_string()
    };
    let line = raw.lines().find(|l| !l.trim().is_empty())?.trim();
    if line.is_empty() {
        None
    } else {
        Some(line.chars().take(80).collect())
    }
}

fn validate_config_file(path: &Path, anomalies: &mut Vec<HubConfigAnomaly>) -> bool {
    if !path.exists() {
        return true;
    }
    let Ok(content) = std::fs::read_to_string(path) else {
        anomalies.push(HubConfigAnomaly {
            code: "config_unreadable".to_string(),
            severity: "error".to_string(),
            path: path.to_string_lossy().to_string(),
            message: "Unable to read configuration file".to_string(),
        });
        return false;
    };
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    match ext.as_str() {
        "json" => {
            if let Err(err) = serde_json::from_str::<serde_json::Value>(&content) {
                anomalies.push(HubConfigAnomaly {
                    code: "invalid_json".to_string(),
                    severity: "error".to_string(),
                    path: path.to_string_lossy().to_string(),
                    message: format!("Invalid JSON syntax: {err}"),
                });
                return false;
            }
        }
        "toml" => {
            if let Err(err) = toml::from_str::<toml::Value>(&content) {
                anomalies.push(HubConfigAnomaly {
                    code: "invalid_toml".to_string(),
                    severity: "error".to_string(),
                    path: path.to_string_lossy().to_string(),
                    message: format!("Invalid TOML syntax: {err}"),
                });
                return false;
            }
        }
        _ => {}
    }
    true
}

fn detect_hooks_status(
    agent: HubAgentId,
    home: &Path,
    config_path: &Path,
    anomalies: &mut Vec<HubConfigAnomaly>,
) -> HubHooksStatus {
    let hook_file = match agent {
        HubAgentId::Claude => home.join(".claude/settings.json"),
        HubAgentId::Codex => home.join(".codex/hooks.json"),
        HubAgentId::Cursor => home.join(".cursor/hooks.json"),
        HubAgentId::Gemini => home.join(".gemini/settings.json"),
        HubAgentId::Agy => home.join(".gemini/antigravity-cli/settings.json"),
        HubAgentId::OpenCode => home.join(".config/opencode/plugins/adeck-opencode-plugin.js"),
        HubAgentId::TraeCli => config_path.to_path_buf(),
    };
    if !hook_file.exists() {
        return HubHooksStatus::Missing;
    }
    if agent == HubAgentId::OpenCode {
        return HubHooksStatus::Ok;
    }
    let Ok(content) = std::fs::read_to_string(&hook_file) else {
        return HubHooksStatus::Broken;
    };
    let has_adeck_hook = content.contains("adeck")
        || content.contains("agent-tty")
        || content.contains("adeck-bridge");
    if has_adeck_hook {
        HubHooksStatus::Ok
    } else {
        anomalies.push(HubConfigAnomaly {
            code: "hooks_missing".to_string(),
            severity: "warning".to_string(),
            path: hook_file.to_string_lossy().to_string(),
            message: format!("Adeck hooks not detected in {}", hook_file.display()),
        });
        HubHooksStatus::Missing
    }
}

fn check_broken_symlinks(dir: &Path, anomalies: &mut Vec<HubConfigAnomaly>) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() && !path.exists() {
            anomalies.push(HubConfigAnomaly {
                code: "broken_symlink".to_string(),
                severity: "warning".to_string(),
                path: path.to_string_lossy().to_string(),
                message: "Broken symlink in agent skills directory".to_string(),
            });
        }
    }
}
