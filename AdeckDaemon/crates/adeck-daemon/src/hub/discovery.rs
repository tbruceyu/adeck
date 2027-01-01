use std::collections::HashSet;
use std::path::{Path, PathBuf};

use adeck_daemon_core::{HubAgentId, HubAssetKind, HubDiscoveredAsset, HubDiscoveryState};

use super::{HubManager, MAX_ASSET_FILE_BYTES, sha256_bytes, should_ignore_name};

impl HubManager {
    /// Performs a strictly read-only scan across all 7 primary CLI Agents plus
    /// `~/.agents/skills`, classifying every discovered Skill, Rule, Command,
    /// and MCP config as `Managed`, `UnmanagedLocal`, or `ExternalSymlink`.
    pub fn discover_local_assets(&self) -> Vec<HubDiscoveredAsset> {
        let mut results = Vec::new();
        let mut seen_paths = HashSet::new();
        let canonical_root = self.hub_root();

        // 1. Shared `~/.agents/skills` directory.
        let shared_skills = self.shared_agents_skills_dir();
        self.scan_skills_dir(
            "shared",
            &shared_skills,
            &canonical_root,
            &mut seen_paths,
            &mut results,
        );

        // 2. Per-Agent native directories.
        for &agent in &HubAgentId::ALL {
            let agent_key = agent.as_str();

            let skills_dir = self.native_skills_dir(agent);
            self.scan_skills_dir(
                agent_key,
                &skills_dir,
                &canonical_root,
                &mut seen_paths,
                &mut results,
            );

            let rules_path = self.native_rules_path(agent);
            self.scan_rule_path(
                agent_key,
                &rules_path,
                &canonical_root,
                &mut seen_paths,
                &mut results,
            );

            let commands_dir = self.native_commands_dir(agent);
            self.scan_commands_dir(
                agent_key,
                &commands_dir,
                &canonical_root,
                &mut seen_paths,
                &mut results,
            );

            let mcp_path = self.native_mcp_config_path(agent);
            self.scan_mcp_servers(agent_key, &mcp_path, &mut seen_paths, &mut results);
        }

        results.sort_by(|a, b| {
            a.kind
                .as_str()
                .cmp(b.kind.as_str())
                .then_with(|| a.slug.cmp(&b.slug))
                .then_with(|| a.agent.cmp(&b.agent))
        });
        results
    }

    fn scan_skills_dir(
        &self,
        agent_key: &str,
        dir: &Path,
        canonical_root: &Path,
        seen_paths: &mut HashSet<String>,
        out: &mut Vec<HubDiscoveredAsset>,
    ) {
        if self.is_excluded_cache_path(dir) {
            return;
        }
        let Ok(entries) = std::fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if should_ignore_name(name) || self.is_excluded_cache_path(&path) {
                continue;
            }
            let path_key = format!("skill:{agent_key}:{}", path.display());
            if !seen_paths.insert(path_key) {
                continue;
            }
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            let is_symlink = meta.file_type().is_symlink();
            let symlink_target = if is_symlink {
                std::fs::read_link(&path)
                    .ok()
                    .map(|p| p.to_string_lossy().to_string())
            } else {
                None
            };
            if !path.is_dir() {
                continue;
            }
            // Treat as a Skill if SKILL.md exists or directory has markdown/script content.
            let skill_md = path.join("SKILL.md");
            let title = extract_skill_title(&skill_md).unwrap_or_else(|| name.to_string());
            let (file_count, total_bytes, ignored_entries) = inspect_directory_stats(&path);
            let discovery_state = classify_path_state(
                &path,
                is_symlink,
                symlink_target.as_deref(),
                canonical_root,
                self.store
                    .get_hub_asset_by_kind_slug(HubAssetKind::Skill, name)
                    .ok()
                    .flatten()
                    .is_some(),
            );
            out.push(HubDiscoveredAsset {
                id: format!(
                    "disc-skill-{}",
                    &sha256_bytes(format!("{agent_key}:{}", path.display()).as_bytes())[..12]
                ),
                kind: HubAssetKind::Skill,
                slug: name.to_string(),
                title,
                agent: agent_key.to_string(),
                path: path.to_string_lossy().to_string(),
                discovery_state,
                symlink_target,
                file_count,
                total_bytes,
                ignored_entries,
            });
        }
    }

    fn scan_rule_path(
        &self,
        agent_key: &str,
        path: &Path,
        canonical_root: &Path,
        seen_paths: &mut HashSet<String>,
        out: &mut Vec<HubDiscoveredAsset>,
    ) {
        if !path.exists() {
            return;
        }
        if path.is_file() {
            let path_key = format!("rule:{agent_key}:{}", path.display());
            if !seen_paths.insert(path_key) {
                return;
            }
            let name = path
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("rules.md");
            let slug = format!("{agent_key}-{}", name.to_ascii_lowercase().replace('.', "-"));
            let meta = std::fs::symlink_metadata(path).ok();
            let is_symlink = meta.as_ref().is_some_and(|m| m.file_type().is_symlink());
            let symlink_target = if is_symlink {
                std::fs::read_link(path)
                    .ok()
                    .map(|p| p.to_string_lossy().to_string())
            } else {
                None
            };
            let byte_size = std::fs::metadata(path).map(|m| m.len()).unwrap_or(0);
            let discovery_state = classify_path_state(
                path,
                is_symlink,
                symlink_target.as_deref(),
                canonical_root,
                self.store
                    .get_hub_asset_by_kind_slug(HubAssetKind::Rule, &slug)
                    .ok()
                    .flatten()
                    .is_some(),
            );
            out.push(HubDiscoveredAsset {
                id: format!(
                    "disc-rule-{}",
                    &sha256_bytes(format!("{agent_key}:{}", path.display()).as_bytes())[..12]
                ),
                kind: HubAssetKind::Rule,
                slug,
                title: format!("{agent_key}: {name}"),
                agent: agent_key.to_string(),
                path: path.to_string_lossy().to_string(),
                discovery_state,
                symlink_target,
                file_count: 1,
                total_bytes: byte_size,
                ignored_entries: Vec::new(),
            });
        } else if path.is_dir() {
            let Ok(entries) = std::fs::read_dir(path) else {
                return;
            };
            for entry in entries.flatten() {
                let child = entry.path();
                if child.is_file() {
                    self.scan_rule_path(agent_key, &child, canonical_root, seen_paths, out);
                }
            }
        }
    }

    fn scan_commands_dir(
        &self,
        agent_key: &str,
        dir: &Path,
        canonical_root: &Path,
        seen_paths: &mut HashSet<String>,
        out: &mut Vec<HubDiscoveredAsset>,
    ) {
        let Ok(entries) = std::fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_file() {
                continue;
            }
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if should_ignore_name(name) {
                continue;
            }
            let path_key = format!("cmd:{agent_key}:{}", path.display());
            if !seen_paths.insert(path_key) {
                continue;
            }
            let slug = path
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or(name)
                .to_string();
            let meta = std::fs::symlink_metadata(&path).ok();
            let is_symlink = meta.as_ref().is_some_and(|m| m.file_type().is_symlink());
            let symlink_target = if is_symlink {
                std::fs::read_link(&path)
                    .ok()
                    .map(|p| p.to_string_lossy().to_string())
            } else {
                None
            };
            let byte_size = std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
            let discovery_state = classify_path_state(
                &path,
                is_symlink,
                symlink_target.as_deref(),
                canonical_root,
                self.store
                    .get_hub_asset_by_kind_slug(HubAssetKind::Command, &slug)
                    .ok()
                    .flatten()
                    .is_some(),
            );
            out.push(HubDiscoveredAsset {
                id: format!(
                    "disc-cmd-{}",
                    &sha256_bytes(format!("{agent_key}:{}", path.display()).as_bytes())[..12]
                ),
                kind: HubAssetKind::Command,
                slug: slug.clone(),
                title: format!("/{slug}"),
                agent: agent_key.to_string(),
                path: path.to_string_lossy().to_string(),
                discovery_state,
                symlink_target,
                file_count: 1,
                total_bytes: byte_size,
                ignored_entries: Vec::new(),
            });
        }
    }

    fn scan_mcp_servers(
        &self,
        agent_key: &str,
        config_path: &Path,
        seen_paths: &mut HashSet<String>,
        out: &mut Vec<HubDiscoveredAsset>,
    ) {
        if !config_path.is_file() {
            return;
        }
        let Ok(content) = std::fs::read_to_string(config_path) else {
            return;
        };
        let ext = config_path
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("");
        let names: Vec<String> = if ext.eq_ignore_ascii_case("toml") {
            toml::from_str::<toml::Value>(&content)
                .ok()
                .and_then(|v| v.get("mcp_servers").and_then(|m| m.as_table()).cloned())
                .map(|tbl| tbl.keys().cloned().collect())
                .unwrap_or_default()
        } else {
            serde_json::from_str::<serde_json::Value>(&content)
                .ok()
                .and_then(|v| {
                    v.get("mcpServers")
                        .or_else(|| v.get("mcp"))
                        .and_then(|m| m.as_object())
                        .cloned()
                })
                .map(|obj| obj.keys().cloned().collect())
                .unwrap_or_default()
        };

        for name in names {
            let path_key = format!("mcp:{agent_key}:{name}");
            if !seen_paths.insert(path_key) {
                continue;
            }
            let managed = self
                .store
                .get_hub_asset_by_kind_slug(HubAssetKind::Mcp, &name)
                .ok()
                .flatten()
                .is_some();
            out.push(HubDiscoveredAsset {
                id: format!(
                    "disc-mcp-{}",
                    &sha256_bytes(format!("{agent_key}:{name}").as_bytes())[..12]
                ),
                kind: HubAssetKind::Mcp,
                slug: name.clone(),
                title: name,
                agent: agent_key.to_string(),
                path: config_path.to_string_lossy().to_string(),
                discovery_state: if managed {
                    HubDiscoveryState::Managed
                } else {
                    HubDiscoveryState::UnmanagedLocal
                },
                symlink_target: None,
                file_count: 1,
                total_bytes: 0,
                ignored_entries: Vec::new(),
            });
        }
    }
}

fn classify_path_state(
    path: &Path,
    is_symlink: bool,
    symlink_target: Option<&str>,
    canonical_root: &Path,
    has_managed_record: bool,
) -> HubDiscoveryState {
    if is_symlink {
        if let Some(target) = symlink_target {
            let resolved = std::fs::canonicalize(path).unwrap_or_else(|_| PathBuf::from(target));
            let canonical_store =
                std::fs::canonicalize(canonical_root).unwrap_or_else(|_| canonical_root.to_path_buf());
            if resolved.starts_with(&canonical_store) {
                return HubDiscoveryState::Managed;
            }
        }
        return HubDiscoveryState::ExternalSymlink;
    }
    if has_managed_record {
        HubDiscoveryState::Managed
    } else {
        HubDiscoveryState::UnmanagedLocal
    }
}

fn extract_skill_title(skill_md: &Path) -> Option<String> {
    let content = std::fs::read_to_string(skill_md).ok()?;
    for line in content.lines().take(20) {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("name:") {
            let cleaned = rest.trim().trim_matches('"').trim_matches('\'');
            if !cleaned.is_empty() {
                return Some(cleaned.to_string());
            }
        }
        if let Some(rest) = trimmed.strip_prefix("# ") {
            let cleaned = rest.trim();
            if !cleaned.is_empty() {
                return Some(cleaned.to_string());
            }
        }
    }
    None
}

fn inspect_directory_stats(root: &Path) -> (usize, u64, Vec<String>) {
    let mut file_count = 0usize;
    let mut total_bytes = 0u64;
    let mut ignored = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let p = entry.path();
            let Some(name) = p.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if should_ignore_name(name) {
                ignored.push(name.to_string());
                continue;
            }
            let Ok(meta) = std::fs::symlink_metadata(&p) else {
                continue;
            };
            if meta.is_dir() {
                stack.push(p);
            } else if meta.is_file() {
                if meta.len() > MAX_ASSET_FILE_BYTES {
                    ignored.push(format!("{name} (>{}MB)", MAX_ASSET_FILE_BYTES / (1024 * 1024)));
                    continue;
                }
                file_count += 1;
                total_bytes = total_bytes.saturating_add(meta.len());
            }
        }
    }
    ignored.sort();
    ignored.dedup();
    (file_count, total_bytes, ignored)
}
