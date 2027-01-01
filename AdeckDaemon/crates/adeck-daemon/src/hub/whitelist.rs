use std::path::{Path, PathBuf};
use std::process::Command;

use adeck_daemon_core::{
    DEFAULT_MAX_IMAGE_BYTES, DEFAULT_MAX_VIDEO_BYTES, HubTranscriptPolicy,
    HubTranscriptWhitelistEntry,
};
use anyhow::{Result, bail};
use chrono::Utc;
use uuid::Uuid;

use super::HubManager;

#[derive(Debug, Clone, serde::Deserialize)]
pub struct UpsertWhitelistProjectRequest {
    pub project_path: String,
    #[serde(default)]
    pub display_name: Option<String>,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default = "default_true")]
    pub include_images: bool,
    #[serde(default)]
    pub include_videos: bool,
    #[serde(default = "default_true")]
    pub include_files: bool,
    #[serde(default)]
    pub max_image_bytes: Option<u64>,
    #[serde(default)]
    pub max_video_bytes: Option<u64>,
}

fn default_true() -> bool {
    true
}

impl HubManager {
    pub fn get_transcript_policy(&self) -> Result<HubTranscriptPolicy> {
        self.store.load_hub_transcript_policy()
    }

    pub fn update_transcript_policy(&self, policy: HubTranscriptPolicy) -> Result<HubTranscriptPolicy> {
        self.store.save_hub_transcript_policy_meta(&policy)?;
        self.store.load_hub_transcript_policy()
    }

    pub fn upsert_whitelist_project(
        &self,
        req: &UpsertWhitelistProjectRequest,
    ) -> Result<HubTranscriptWhitelistEntry> {
        let raw_path = req.project_path.trim();
        if raw_path.is_empty() {
            bail!("project_path is required");
        }
        let expanded = if let Some(rest) = raw_path.strip_prefix("~/") {
            self.home_dir.join(rest)
        } else {
            PathBuf::from(raw_path)
        };
        let canonical = std::fs::canonicalize(&expanded).unwrap_or(expanded);
        let canonical_str = canonical.to_string_lossy().to_string();
        let canonical_key = canonical_str.trim_end_matches('/').to_string();
        let git_fingerprint = compute_git_repo_fingerprint(&canonical, &self.home_dir);
        let display_name = req
            .display_name
            .clone()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| {
                canonical
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or(&canonical_key)
                    .to_string()
            });

        let now = Utc::now();
        let entry = HubTranscriptWhitelistEntry {
            id: format!("wl-{}", Uuid::new_v4().simple()),
            project_path: canonical_str,
            canonical_key,
            git_fingerprint,
            display_name,
            enabled: req.enabled,
            pinned: req.pinned,
            include_images: req.include_images,
            include_videos: req.include_videos,
            include_files: req.include_files,
            max_image_bytes: req.max_image_bytes.unwrap_or(DEFAULT_MAX_IMAGE_BYTES),
            max_video_bytes: req.max_video_bytes.unwrap_or(DEFAULT_MAX_VIDEO_BYTES),
            created_at: now,
            updated_at: now,
        };
        self.store.upsert_hub_whitelist_entry(&entry)?;
        Ok(entry)
    }

    pub fn remove_whitelist_project(&self, id: &str) -> Result<bool> {
        self.store.delete_hub_whitelist_entry(id)
    }
}

/// Computes a portable cross-machine repository fingerprint using the normalized
/// `git remote origin` URL plus repo-relative subdirectory path. Falls back to
/// a `~`-relative path when the directory is not inside a Git repository.
pub fn compute_git_repo_fingerprint(dir: &Path, home_dir: &Path) -> Option<String> {
    if dir.is_dir() {
        let remote = Command::new("git")
            .args(["-C", &dir.to_string_lossy(), "config", "--get", "remote.origin.url"])
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .filter(|s| !s.is_empty());

        if let Some(remote_url) = remote {
            let normalized = normalize_git_remote_url(&remote_url);
            let rel_prefix = Command::new("git")
                .args(["-C", &dir.to_string_lossy(), "rev-parse", "--show-prefix"])
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().trim_matches('/').to_string())
                .unwrap_or_default();
            return Some(if rel_prefix.is_empty() {
                format!("git:{normalized}")
            } else {
                format!("git:{normalized}#{rel_prefix}")
            });
        }
    }

    let canonical_home = std::fs::canonicalize(home_dir).unwrap_or_else(|_| home_dir.to_path_buf());
    if let Ok(rel) = dir.strip_prefix(&canonical_home).or_else(|_| dir.strip_prefix(home_dir)) {
        return Some(format!("home:~/{}", rel.to_string_lossy()));
    }
    None
}

/// Normalizes SSH/HTTPS Git remote URLs (`git@github.com:org/repo.git` or
/// `https://github.com/org/repo.git`) into a canonical `host/org/repo` key.
pub fn normalize_git_remote_url(raw: &str) -> String {
    let trimmed = raw.trim().trim_end_matches('/').trim_end_matches(".git");
    if let Some(rest) = trimmed.strip_prefix("git@") {
        return rest.replacen(':', "/", 1).to_ascii_lowercase();
    }
    for prefix in ["https://", "http://", "ssh://git@", "ssh://"] {
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            return rest.to_ascii_lowercase();
        }
    }
    trimmed.to_ascii_lowercase()
}
