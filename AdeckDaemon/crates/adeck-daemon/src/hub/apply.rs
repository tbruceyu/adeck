use std::collections::{BTreeSet, HashMap};
use std::path::{Path, PathBuf};

use adeck_daemon_core::{
    HubAgentId, HubApplyOperation, HubApplyPlan, HubAssetKind, HubAssetRecord, HubDiscoveryState,
    HubSnapshotFileEntry, HubSnapshotRecord, HubSyncScope,
};
use anyhow::{Context, Result, bail};
use chrono::Utc;
use uuid::Uuid;

use crate::cloud_ext::CloudExtension;

use super::{
    HubManager, MAX_ASSET_FILE_BYTES, MAX_RETAINED_SNAPSHOTS, extract_secret_placeholders_from_str,
    redact_payload_to_placeholders, sha256_bytes, sha256_json, should_ignore_name,
    translate_env_syntax_for_agent,
};

#[derive(Debug, Clone, serde::Deserialize)]
pub struct AdoptAssetRequest {
    pub kind: HubAssetKind,
    pub slug: String,
    pub path: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub agent: Option<String>,
    #[serde(default)]
    pub target_agents: Vec<String>,
    #[serde(default)]
    pub sync_scope: HubSyncScope,
    /// When adopting an ExternalSymlink, explicitly snapshot-copy its content
    /// into Canonical Store instead of keeping it local-only.
    #[serde(default)]
    pub copy_external_symlink: bool,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct ApplyExecutionResult {
    pub snapshot: Option<HubSnapshotRecord>,
    pub applied_count: usize,
    pub missing_secrets: Vec<String>,
    pub warnings: Vec<String>,
}

impl HubManager {
    /// Adopts a discovered local Skill, Rule, Command, or MCP entry into the
    /// Canonical Store. External symlinks remain local-only unless
    /// `copy_external_symlink` is explicitly enabled.
    pub fn adopt_local_asset(&self, req: &AdoptAssetRequest) -> Result<HubAssetRecord> {
        let src = PathBuf::from(&req.path);
        if !src.exists() {
            bail!("source path does not exist: {}", src.display());
        }
        let meta = std::fs::symlink_metadata(&src)?;
        let is_external_symlink = meta.file_type().is_symlink()
            && !std::fs::canonicalize(&src)
                .map(|p| p.starts_with(self.hub_root()))
                .unwrap_or(false);

        let mut target_agents = req.target_agents.clone();
        if target_agents.is_empty()
            && let Some(ref agent) = req.agent
            && HubAgentId::parse(agent).is_some()
        {
            target_agents.push(agent.clone());
        }
        if target_agents.is_empty() {
            target_agents = HubAgentId::ALL
                .iter()
                .map(|a| a.as_str().to_string())
                .collect();
        }

        let now = Utc::now();
        let slug = sanitize_slug(&req.slug);
        if slug.is_empty() {
            bail!("asset slug cannot be empty");
        }

        let (payload, secret_placeholders, discovery_state, sync_scope) = match req.kind {
            HubAssetKind::Skill => {
                if is_external_symlink && !req.copy_external_symlink {
                    let target = std::fs::read_link(&src)
                        .ok()
                        .map(|p| p.to_string_lossy().to_string());
                    (
                        serde_json::json!({
                            "external_symlink": true,
                            "symlink_target": target,
                        }),
                        Vec::new(),
                        HubDiscoveryState::ExternalSymlink,
                        HubSyncScope::LocalOnly,
                    )
                } else {
                    let canonical_dir = self.canonical_skills_dir().join(&slug);
                    let files_manifest = copy_skill_directory_filtered(&src, &canonical_dir)?;
                    let payload = serde_json::json!({
                        "canonical_dir": self.normalize_home_placeholder(&canonical_dir.to_string_lossy()),
                        "files": files_manifest,
                    });
                    (payload, Vec::new(), HubDiscoveryState::Managed, req.sync_scope)
                }
            }
            HubAssetKind::Rule | HubAssetKind::Command => {
                let raw = std::fs::read_to_string(&src)
                    .with_context(|| format!("failed to read {}", src.display()))?;
                let normalized = self.normalize_home_placeholder(&raw);
                let placeholders = extract_secret_placeholders_from_str(&normalized);
                let file_name = src
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or("rule.md")
                    .to_string();
                let payload = serde_json::json!({
                    "filename": file_name,
                    "content": normalized,
                });
                (payload, placeholders, HubDiscoveryState::Managed, req.sync_scope)
            }
            HubAssetKind::Mcp => {
                let raw = std::fs::read_to_string(&src)?;
                let server_def = extract_mcp_server_from_file(&src, &raw, &req.slug)?;
                let normalized_str =
                    self.normalize_home_placeholder(&serde_json::to_string(&server_def)?);
                let normalized_val: serde_json::Value =
                    serde_json::from_str(&normalized_str).unwrap_or(server_def);
                let (redacted, placeholders) =
                    redact_payload_to_placeholders(&normalized_val, &slug);
                (redacted, placeholders, HubDiscoveryState::Managed, req.sync_scope)
            }
            HubAssetKind::CliConfigPatch => {
                let raw = std::fs::read_to_string(&src)?;
                let parsed: serde_json::Value = if src
                    .extension()
                    .and_then(|e| e.to_str())
                    .is_some_and(|e| e.eq_ignore_ascii_case("toml"))
                {
                    let tv: toml::Value = toml::from_str(&raw)?;
                    serde_json::to_value(tv)?
                } else {
                    serde_json::from_str(&raw)?
                };
                let stripped = strip_adeck_managed_hooks(parsed);
                let normalized_str =
                    self.normalize_home_placeholder(&serde_json::to_string(&stripped)?);
                let normalized_val: serde_json::Value =
                    serde_json::from_str(&normalized_str).unwrap_or(stripped);
                let (redacted, placeholders) =
                    redact_payload_to_placeholders(&normalized_val, &slug);
                (redacted, placeholders, HubDiscoveryState::Managed, req.sync_scope)
            }
        };

        let content_sha256 = sha256_json(&payload);
        let existing = self.store.get_hub_asset_by_kind_slug(req.kind, &slug)?;
        let record = HubAssetRecord {
            id: existing
                .as_ref()
                .map(|e| e.id.clone())
                .unwrap_or_else(|| format!("hub-{}-{}", req.kind.as_str(), Uuid::new_v4().simple())),
            kind: req.kind,
            slug: slug.clone(),
            title: req.title.clone().unwrap_or_else(|| slug.clone()),
            description: existing
                .as_ref()
                .map(|e| e.description.clone())
                .unwrap_or_default(),
            target_agents,
            local_enabled: true,
            sync_scope,
            discovery_state,
            source_path: Some(req.path.clone()),
            content_sha256,
            base_revision: existing.as_ref().map(|e| e.base_revision).unwrap_or(0),
            base_sha256: existing.and_then(|e| e.base_sha256),
            payload,
            secret_placeholders,
            created_at: now,
            updated_at: now,
            deleted_at: None,
        };
        self.store.upsert_hub_asset(&record)?;
        Ok(record)
    }

    /// Computes a deterministic Dry-Run Apply / Restore Plan with unified file
    /// diffs, symlink changes, and any unresolved `${secret:name}` placeholders.
    pub fn preview_apply(
        &self,
        asset_ids: Option<&[String]>,
        cloud: &dyn CloudExtension,
        secret_overrides: &HashMap<String, String>,
    ) -> Result<HubApplyPlan> {
        let all_assets = self.store.list_hub_assets(None, false)?;
        let selected: Vec<&HubAssetRecord> = match asset_ids {
            Some(ids) if !ids.is_empty() => all_assets
                .iter()
                .filter(|a| ids.iter().any(|id| id == &a.id))
                .collect(),
            _ => all_assets.iter().collect(),
        };

        let mut operations = Vec::new();
        let mut missing_secrets = BTreeSet::new();
        let mut affected_paths = BTreeSet::new();
        let mut warnings = Vec::new();

        for asset in selected {
            if !asset.local_enabled || asset.discovery_state == HubDiscoveryState::ExternalSymlink {
                continue;
            }
            for placeholder in &asset.secret_placeholders {
                let resolved = secret_overrides
                    .get(placeholder)
                    .cloned()
                    .or_else(|| cloud.resolve_secret(placeholder));
                if resolved.is_none() {
                    missing_secrets.insert(placeholder.clone());
                }
            }

            for agent_str in &asset.target_agents {
                let Some(agent) = HubAgentId::parse(agent_str) else {
                    continue;
                };
                match asset.kind {
                    HubAssetKind::Skill => {
                        let canonical_dir = self.canonical_skills_dir().join(&asset.slug);
                        let target = self.native_skills_dir(agent).join(&asset.slug);
                        if !canonical_dir.exists() {
                            warnings.push(format!(
                                "Canonical skill directory missing for '{}'; skipping {}",
                                asset.slug,
                                target.display()
                            ));
                            continue;
                        }
                        let already_linked = std::fs::read_link(&target)
                            .ok()
                            .is_some_and(|t| t == canonical_dir);
                        if !already_linked {
                            affected_paths.insert(target.to_string_lossy().to_string());
                            operations.push(HubApplyOperation {
                                op: "symlink".to_string(),
                                target_path: target.to_string_lossy().to_string(),
                                agent: Some(agent.as_str().to_string()),
                                asset_id: Some(asset.id.clone()),
                                diff_preview: Some(format!(
                                    "+ symlink {} -> {}",
                                    target.display(),
                                    canonical_dir.display()
                                )),
                                symlink_target: Some(canonical_dir.to_string_lossy().to_string()),
                            });
                        }
                    }
                    HubAssetKind::Rule => {
                        let content = asset
                            .payload
                            .get("content")
                            .and_then(|v| v.as_str())
                            .unwrap_or("");
                        let rendered =
                            self.resolve_placeholders_for_agent(agent, content, cloud, secret_overrides);
                        let target = self.resolve_rule_target_path(agent, asset);
                        let existing = std::fs::read_to_string(&target).ok();
                        if existing.as_deref() != Some(rendered.as_str()) {
                            let op = if existing.is_some() { "update" } else { "create" };
                            affected_paths.insert(target.to_string_lossy().to_string());
                            operations.push(HubApplyOperation {
                                op: op.to_string(),
                                target_path: target.to_string_lossy().to_string(),
                                agent: Some(agent.as_str().to_string()),
                                asset_id: Some(asset.id.clone()),
                                diff_preview: Some(build_simple_diff(
                                    existing.as_deref().unwrap_or(""),
                                    &rendered,
                                )),
                                symlink_target: None,
                            });
                        }
                    }
                    HubAssetKind::Command => {
                        let content = asset
                            .payload
                            .get("content")
                            .and_then(|v| v.as_str())
                            .unwrap_or("");
                        let rendered =
                            self.resolve_placeholders_for_agent(agent, content, cloud, secret_overrides);
                        let filename = asset
                            .payload
                            .get("filename")
                            .and_then(|v| v.as_str())
                            .map(ToString::to_string)
                            .unwrap_or_else(|| format!("{}.md", asset.slug));
                        let target = self.native_commands_dir(agent).join(filename);
                        let existing = std::fs::read_to_string(&target).ok();
                        if existing.as_deref() != Some(rendered.as_str()) {
                            let op = if existing.is_some() { "update" } else { "create" };
                            affected_paths.insert(target.to_string_lossy().to_string());
                            operations.push(HubApplyOperation {
                                op: op.to_string(),
                                target_path: target.to_string_lossy().to_string(),
                                agent: Some(agent.as_str().to_string()),
                                asset_id: Some(asset.id.clone()),
                                diff_preview: Some(build_simple_diff(
                                    existing.as_deref().unwrap_or(""),
                                    &rendered,
                                )),
                                symlink_target: None,
                            });
                        }
                    }
                    HubAssetKind::Mcp => {
                        let target = self.native_mcp_config_path(agent);
                        let existing = std::fs::read_to_string(&target).ok().unwrap_or_default();
                        let merged = self.compute_merged_mcp_config(
                            agent,
                            &target,
                            &existing,
                            &asset.slug,
                            &asset.payload,
                            cloud,
                            secret_overrides,
                        )?;
                        if existing != merged {
                            affected_paths.insert(target.to_string_lossy().to_string());
                            operations.push(HubApplyOperation {
                                op: "patch".to_string(),
                                target_path: target.to_string_lossy().to_string(),
                                agent: Some(agent.as_str().to_string()),
                                asset_id: Some(asset.id.clone()),
                                diff_preview: Some(build_simple_diff(&existing, &merged)),
                                symlink_target: None,
                            });
                        }
                    }
                    HubAssetKind::CliConfigPatch => {
                        let target = self.native_settings_path(agent);
                        let existing = std::fs::read_to_string(&target).ok().unwrap_or_default();
                        let merged = self.compute_merged_cli_settings(
                            agent,
                            &target,
                            &existing,
                            &asset.payload,
                            cloud,
                            secret_overrides,
                        )?;
                        if existing != merged {
                            affected_paths.insert(target.to_string_lossy().to_string());
                            operations.push(HubApplyOperation {
                                op: "patch".to_string(),
                                target_path: target.to_string_lossy().to_string(),
                                agent: Some(agent.as_str().to_string()),
                                asset_id: Some(asset.id.clone()),
                                diff_preview: Some(build_simple_diff(&existing, &merged)),
                                symlink_target: None,
                            });
                        }
                    }
                }
            }
        }

        Ok(HubApplyPlan {
            plan_id: format!("plan-{}", Uuid::new_v4().simple()),
            operations,
            missing_secrets: missing_secrets.into_iter().collect(),
            affected_paths: affected_paths.into_iter().collect(),
            warnings,
        })
    }

    /// Executes an Apply / Restore plan with an automatic pre-write rolling
    /// local snapshot, atomic file writes, and optional post-apply hooks repair.
    pub fn execute_apply(
        &self,
        reason: &str,
        asset_ids: Option<&[String]>,
        cloud: &dyn CloudExtension,
        secret_overrides: &HashMap<String, String>,
        repair_hooks: bool,
    ) -> Result<ApplyExecutionResult> {
        let plan = self.preview_apply(asset_ids, cloud, secret_overrides)?;
        if plan.operations.is_empty() && !repair_hooks {
            return Ok(ApplyExecutionResult {
                snapshot: None,
                applied_count: 0,
                missing_secrets: plan.missing_secrets,
                warnings: plan.warnings,
            });
        }

        let affected: Vec<PathBuf> = plan.affected_paths.iter().map(PathBuf::from).collect();
        let snapshot = if !affected.is_empty() {
            Some(self.create_snapshot(reason, &affected)?)
        } else {
            None
        };

        let all_assets = self.store.list_hub_assets(None, false)?;
        let by_id: HashMap<&str, &HubAssetRecord> =
            all_assets.iter().map(|a| (a.id.as_str(), a)).collect();

        let mut applied_count = 0usize;
        let mut warnings = plan.warnings;
        let mut touched_agents = BTreeSet::new();

        for op in &plan.operations {
            let target = PathBuf::from(&op.target_path);
            let Some(asset_id) = op.asset_id.as_deref() else {
                continue;
            };
            let Some(asset) = by_id.get(asset_id) else {
                continue;
            };
            let Some(agent) = op.agent.as_deref().and_then(HubAgentId::parse) else {
                continue;
            };
            touched_agents.insert(agent);

            match op.op.as_str() {
                "symlink" => {
                    if let Some(ref link_target) = op.symlink_target {
                        let canonical = PathBuf::from(link_target);
                        if let Some(parent) = target.parent() {
                            std::fs::create_dir_all(parent)?;
                        }
                        if target.exists() || std::fs::symlink_metadata(&target).is_ok() {
                            remove_path_any(&target)?;
                        }
                        #[cfg(unix)]
                        {
                            if std::os::unix::fs::symlink(&canonical, &target).is_err() {
                                let _ = copy_skill_directory_filtered(&canonical, &target)?;
                            }
                        }
                        #[cfg(not(unix))]
                        {
                            let _ = copy_skill_directory_filtered(&canonical, &target)?;
                        }
                        applied_count += 1;
                    }
                }
                "create" | "update" => {
                    let content = asset
                        .payload
                        .get("content")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    let rendered = self.resolve_placeholders_for_agent(
                        agent,
                        content,
                        cloud,
                        secret_overrides,
                    );
                    atomic_write_text(&target, &rendered)?;
                    applied_count += 1;
                }
                "patch" => {
                    let existing = std::fs::read_to_string(&target).ok().unwrap_or_default();
                    let merged = if asset.kind == HubAssetKind::Mcp {
                        self.compute_merged_mcp_config(
                            agent,
                            &target,
                            &existing,
                            &asset.slug,
                            &asset.payload,
                            cloud,
                            secret_overrides,
                        )?
                    } else {
                        self.compute_merged_cli_settings(
                            agent,
                            &target,
                            &existing,
                            &asset.payload,
                            cloud,
                            secret_overrides,
                        )?
                    };
                    atomic_write_text(&target, &merged)?;
                    applied_count += 1;
                }
                _ => {}
            }
        }

        if repair_hooks {
            for agent in touched_agents {
                if let Err(err) = self.repair_agent_hooks(agent) {
                    warnings.push(format!("Hooks repair warning for {}: {err}", agent.as_str()));
                }
            }
        }

        Ok(ApplyExecutionResult {
            snapshot,
            applied_count,
            missing_secrets: plan.missing_secrets,
            warnings,
        })
    }

    /// Captures a pre-write local backup snapshot for the specified paths and
    /// automatically prunes old snapshots beyond `MAX_RETAINED_SNAPSHOTS`.
    pub fn create_snapshot(&self, reason: &str, paths: &[PathBuf]) -> Result<HubSnapshotRecord> {
        let id = format!("snap-{}", Uuid::new_v4().simple());
        let snap_dir = self.snapshots_dir().join(&id);
        std::fs::create_dir_all(&snap_dir)?;

        let mut files = Vec::new();
        let mut total_bytes = 0u64;

        for (idx, path) in paths.iter().enumerate() {
            let backup_rel = format!("item-{idx:03}");
            let backup_abs = snap_dir.join(&backup_rel);
            let meta = std::fs::symlink_metadata(path).ok();

            let (existed_before, is_symlink, symlink_target, mode, byte_size) = match meta {
                None => (false, false, None, None, 0),
                Some(m) if m.file_type().is_symlink() => {
                    let target = std::fs::read_link(path)
                        .ok()
                        .map(|p| p.to_string_lossy().to_string());
                    (true, true, target, None, 0)
                }
                Some(m) if m.is_file() => {
                    let data = std::fs::read(path).unwrap_or_default();
                    std::fs::write(&backup_abs, &data)?;
                    #[cfg(unix)]
                    let mode = {
                        use std::os::unix::fs::PermissionsExt;
                        Some(m.permissions().mode())
                    };
                    #[cfg(not(unix))]
                    let mode = None;
                    (true, false, None, mode, data.len() as u64)
                }
                Some(_) => {
                    // Directory backup (e.g. unmanaged skill replaced by symlink).
                    let _ = copy_skill_directory_filtered(path, &backup_abs);
                    let bytes = dir_byte_size(&backup_abs);
                    (true, false, None, None, bytes)
                }
            };

            total_bytes = total_bytes.saturating_add(byte_size);
            files.push(HubSnapshotFileEntry {
                original_path: path.to_string_lossy().to_string(),
                backup_rel_path: backup_rel,
                existed_before,
                is_symlink,
                symlink_target,
                mode,
                byte_size,
            });
        }

        let record = HubSnapshotRecord {
            id: id.clone(),
            reason: reason.to_string(),
            created_at: Utc::now(),
            file_count: files.len(),
            total_bytes,
            files,
        };
        let manifest_path = snap_dir.join("manifest.json");
        std::fs::write(&manifest_path, serde_json::to_vec_pretty(&record)?)?;
        self.store.insert_hub_snapshot(&record)?;
        self.prune_old_snapshots()?;
        Ok(record)
    }

    /// Rolls back all files recorded in a previously captured snapshot.
    pub fn rollback_snapshot(&self, snapshot_id: &str) -> Result<HubSnapshotRecord> {
        let Some(snap) = self.store.get_hub_snapshot(snapshot_id)? else {
            bail!("snapshot not found: {snapshot_id}");
        };
        let snap_dir = self.snapshots_dir().join(&snap.id);
        for entry in &snap.files {
            let orig = PathBuf::from(&entry.original_path);
            let backup = snap_dir.join(&entry.backup_rel_path);
            if !entry.existed_before {
                if orig.exists() || std::fs::symlink_metadata(&orig).is_ok() {
                    let _ = remove_path_any(&orig);
                }
                continue;
            }
            if let Some(parent) = orig.parent() {
                std::fs::create_dir_all(parent)?;
            }
            if orig.exists() || std::fs::symlink_metadata(&orig).is_ok() {
                let _ = remove_path_any(&orig);
            }
            if entry.is_symlink {
                #[cfg(unix)]
                if let Some(ref target) = entry.symlink_target {
                    let _ = std::os::unix::fs::symlink(target, &orig);
                }
            } else if backup.is_file() {
                let data = std::fs::read(&backup)?;
                atomic_write_bytes(&orig, &data)?;
                #[cfg(unix)]
                if let Some(mode) = entry.mode {
                    use std::os::unix::fs::PermissionsExt;
                    let _ = std::fs::set_permissions(&orig, std::fs::Permissions::from_mode(mode));
                }
            } else if backup.is_dir() {
                let _ = copy_skill_directory_filtered(&backup, &orig)?;
            }
        }
        Ok(snap)
    }

    fn prune_old_snapshots(&self) -> Result<()> {
        let all = self.store.list_hub_snapshots(200)?;
        if all.len() <= MAX_RETAINED_SNAPSHOTS {
            return Ok(());
        }
        for stale in &all[MAX_RETAINED_SNAPSHOTS..] {
            let dir = self.snapshots_dir().join(&stale.id);
            let _ = std::fs::remove_dir_all(&dir);
            let _ = self.store.delete_hub_snapshot_record(&stale.id);
        }
        Ok(())
    }

    fn resolve_rule_target_path(&self, agent: HubAgentId, asset: &HubAssetRecord) -> PathBuf {
        let base = self.native_rules_path(agent);
        if matches!(agent, HubAgentId::Cursor | HubAgentId::TraeCli) {
            let filename = asset
                .payload
                .get("filename")
                .and_then(|v| v.as_str())
                .map(ToString::to_string)
                .unwrap_or_else(|| format!("{}.md", asset.slug));
            base.join(filename)
        } else {
            base
        }
    }

    fn resolve_placeholders_for_agent(
        &self,
        agent: HubAgentId,
        raw: &str,
        cloud: &dyn CloudExtension,
        overrides: &HashMap<String, String>,
    ) -> String {
        let mut text = self.expand_home_placeholder(raw);
        for name in extract_secret_placeholders_from_str(&text) {
            if let Some(val) = overrides
                .get(&name)
                .cloned()
                .or_else(|| cloud.resolve_secret(&name))
            {
                text = text.replace(&format!("${{secret:{name}}}"), &val);
            }
        }
        translate_env_syntax_for_agent(agent, &text)
    }

    #[allow(clippy::too_many_arguments)]
    fn compute_merged_mcp_config(
        &self,
        agent: HubAgentId,
        target: &Path,
        existing_raw: &str,
        slug: &str,
        payload: &serde_json::Value,
        cloud: &dyn CloudExtension,
        overrides: &HashMap<String, String>,
    ) -> Result<String> {
        let payload_str = serde_json::to_string(payload)?;
        let resolved_str =
            self.resolve_placeholders_for_agent(agent, &payload_str, cloud, overrides);
        let resolved_val: serde_json::Value =
            serde_json::from_str(&resolved_str).unwrap_or_else(|_| payload.clone());

        let is_toml = target
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("toml"));

        if is_toml {
            let mut doc: toml::Table = if existing_raw.trim().is_empty() {
                toml::Table::new()
            } else {
                toml::from_str(existing_raw).unwrap_or_default()
            };
            let entry = doc
                .entry("mcp_servers".to_string())
                .or_insert_with(|| toml::Value::Table(toml::Table::new()));
            if let Some(tbl) = entry.as_table_mut()
                && let Ok(toml_val) = toml::Value::try_from(&resolved_val)
            {
                tbl.insert(slug.to_string(), toml_val);
            }
            Ok(toml::to_string_pretty(&doc)?)
        } else {
            let mut root: serde_json::Value = if existing_raw.trim().is_empty() {
                serde_json::json!({})
            } else {
                serde_json::from_str(existing_raw).unwrap_or_else(|_| serde_json::json!({}))
            };
            let key = if agent == HubAgentId::OpenCode {
                "mcp"
            } else {
                "mcpServers"
            };
            if let Some(obj) = root.as_object_mut() {
                let servers = obj
                    .entry(key.to_string())
                    .or_insert_with(|| serde_json::json!({}));
                if let Some(map) = servers.as_object_mut() {
                    map.insert(slug.to_string(), resolved_val);
                }
            }
            Ok(serde_json::to_string_pretty(&root)? + "\n")
        }
    }

    fn compute_merged_cli_settings(
        &self,
        agent: HubAgentId,
        target: &Path,
        existing_raw: &str,
        patch_payload: &serde_json::Value,
        cloud: &dyn CloudExtension,
        overrides: &HashMap<String, String>,
    ) -> Result<String> {
        let patch_str = serde_json::to_string(patch_payload)?;
        let resolved_str =
            self.resolve_placeholders_for_agent(agent, &patch_str, cloud, overrides);
        let resolved_patch: serde_json::Value =
            serde_json::from_str(&resolved_str).unwrap_or_else(|_| patch_payload.clone());

        let is_toml = target
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("toml"));

        if is_toml {
            let mut base: toml::Value = if existing_raw.trim().is_empty() {
                toml::Value::Table(toml::Table::new())
            } else {
                toml::from_str(existing_raw).unwrap_or(toml::Value::Table(toml::Table::new()))
            };
            if let Ok(patch_toml) = toml::Value::try_from(&resolved_patch) {
                deep_merge_toml(&mut base, &patch_toml);
            }
            Ok(toml::to_string_pretty(&base)?)
        } else {
            let mut base: serde_json::Value = if existing_raw.trim().is_empty() {
                serde_json::json!({})
            } else {
                serde_json::from_str(existing_raw).unwrap_or_else(|_| serde_json::json!({}))
            };
            deep_merge_json_preserving_hooks(&mut base, &resolved_patch);
            Ok(serde_json::to_string_pretty(&base)? + "\n")
        }
    }
}

fn strip_adeck_managed_hooks(mut value: serde_json::Value) -> serde_json::Value {
    if let Some(obj) = value.as_object_mut() {
        obj.remove("hooks");
        obj.remove("projects");
    }
    value
}

fn deep_merge_json_preserving_hooks(base: &mut serde_json::Value, patch: &serde_json::Value) {
    match (base, patch) {
        (serde_json::Value::Object(b), serde_json::Value::Object(p)) => {
            for (k, v) in p {
                if k == "hooks" {
                    continue;
                }
                if let Some(existing) = b.get_mut(k) {
                    deep_merge_json_preserving_hooks(existing, v);
                } else {
                    b.insert(k.clone(), v.clone());
                }
            }
        }
        (b, p) => *b = p.clone(),
    }
}

fn deep_merge_toml(base: &mut toml::Value, patch: &toml::Value) {
    match (base, patch) {
        (toml::Value::Table(b), toml::Value::Table(p)) => {
            for (k, v) in p {
                if k == "hooks" || k == "projects" {
                    continue;
                }
                if let Some(existing) = b.get_mut(k) {
                    deep_merge_toml(existing, v);
                } else {
                    b.insert(k.clone(), v.clone());
                }
            }
        }
        (b, p) => *b = p.clone(),
    }
}

fn extract_mcp_server_from_file(
    path: &Path,
    raw: &str,
    server_name: &str,
) -> Result<serde_json::Value> {
    let is_toml = path
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| e.eq_ignore_ascii_case("toml"));
    if is_toml {
        let doc: toml::Value = toml::from_str(raw)?;
        if let Some(entry) = doc
            .get("mcp_servers")
            .and_then(|t| t.get(server_name))
        {
            return Ok(serde_json::to_value(entry)?);
        }
        bail!("MCP server '{server_name}' not found in {}", path.display());
    }
    let doc: serde_json::Value = serde_json::from_str(raw)?;
    if let Some(entry) = doc
        .get("mcpServers")
        .or_else(|| doc.get("mcp"))
        .and_then(|m| m.get(server_name))
    {
        return Ok(entry.clone());
    }
    bail!("MCP server '{server_name}' not found in {}", path.display())
}

/// Copies a Skill directory into the Canonical Store while filtering ignored
/// build/venv/secret artifacts and preserving POSIX `0755` executable bits.
fn copy_skill_directory_filtered(src: &Path, dst: &Path) -> Result<Vec<serde_json::Value>> {
    if dst.exists() {
        std::fs::remove_dir_all(dst)?;
    }
    std::fs::create_dir_all(dst)?;
    let mut manifest = Vec::new();
    copy_dir_recursive(src, src, dst, &mut manifest)?;
    Ok(manifest)
}

fn copy_dir_recursive(
    root: &Path,
    cur: &Path,
    dst_root: &Path,
    manifest: &mut Vec<serde_json::Value>,
) -> Result<()> {
    for entry in std::fs::read_dir(cur)? {
        let entry = entry?;
        let p = entry.path();
        let Some(name) = p.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if should_ignore_name(name) {
            continue;
        }
        let rel = p.strip_prefix(root)?;
        let target = dst_root.join(rel);
        let meta = std::fs::metadata(&p)?;
        if meta.is_dir() {
            std::fs::create_dir_all(&target)?;
            copy_dir_recursive(root, &p, dst_root, manifest)?;
        } else if meta.is_file() {
            if meta.len() > MAX_ASSET_FILE_BYTES {
                continue;
            }
            if let Some(parent) = target.parent() {
                std::fs::create_dir_all(parent)?;
            }
            let data = std::fs::read(&p)?;
            std::fs::write(&target, &data)?;
            #[cfg(unix)]
            let mode = {
                use std::os::unix::fs::PermissionsExt;
                let m = meta.permissions().mode() & 0o777;
                let _ = std::fs::set_permissions(&target, std::fs::Permissions::from_mode(m));
                m
            };
            #[cfg(not(unix))]
            let mode = 0o644u32;
            manifest.push(serde_json::json!({
                "path": rel.to_string_lossy(),
                "sha256": sha256_bytes(&data),
                "size": data.len(),
                "mode": mode,
            }));
        }
    }
    Ok(())
}

fn remove_path_any(path: &Path) -> Result<()> {
    let meta = std::fs::symlink_metadata(path)?;
    if meta.file_type().is_symlink() || meta.is_file() {
        std::fs::remove_file(path)?;
    } else if meta.is_dir() {
        std::fs::remove_dir_all(path)?;
    }
    Ok(())
}

fn dir_byte_size(root: &Path) -> u64 {
    let mut total = 0u64;
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let p = entry.path();
            if let Ok(m) = std::fs::metadata(&p) {
                if m.is_dir() {
                    stack.push(p);
                } else {
                    total = total.saturating_add(m.len());
                }
            }
        }
    }
    total
}

fn atomic_write_text(path: &Path, content: &str) -> Result<()> {
    atomic_write_bytes(path, content.as_bytes())
}

fn atomic_write_bytes(path: &Path, bytes: &[u8]) -> Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let tmp = path.with_extension(format!("adeck-tmp-{}", Uuid::new_v4().simple()));
    std::fs::write(&tmp, bytes)?;
    std::fs::rename(&tmp, path)?;
    Ok(())
}

fn sanitize_slug(raw: &str) -> String {
    let mut out = String::new();
    for ch in raw.trim().chars() {
        if ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' || ch == '.' {
            out.push(ch.to_ascii_lowercase());
        } else if !out.ends_with('-') {
            out.push('-');
        }
    }
    out.trim_matches('-').to_string()
}

fn build_simple_diff(before: &str, after: &str) -> String {
    let mut out = String::new();
    let old_lines: Vec<&str> = before.lines().collect();
    let new_lines: Vec<&str> = after.lines().collect();
    let max_len = old_lines.len().max(new_lines.len()).min(120);
    for idx in 0..max_len {
        let a = old_lines.get(idx).copied();
        let b = new_lines.get(idx).copied();
        if a != b {
            if let Some(line) = a {
                out.push_str(&format!("- {line}\n"));
            }
            if let Some(line) = b {
                out.push_str(&format!("+ {line}\n"));
            }
        }
    }
    if out.is_empty() {
        "(no textual diff)".to_string()
    } else {
        out
    }
}
