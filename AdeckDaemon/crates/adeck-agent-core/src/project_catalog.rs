//! Cross-platform local CLI Agent session discovery and unified project ranking.
//!
//! Shared between macOS and headless remote Linux `adeck-daemon` instances so
//! project discovery, session attribution, and Cloud Vault whitelist ordering
//! follow the exact same canonical sorting rules everywhere:
//!   1. Agent session count descending
//!   2. Most recent session timestamp descending
//!   3. Canonical path ascending

use std::collections::{BTreeSet, HashMap, HashSet};
use std::fs::File;
use std::io::{BufRead, BufReader, Read};
use std::path::{Component, Path, PathBuf};
use std::time::UNIX_EPOCH;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::session_store::{AgentSessionStore, clean_summary_title};
use crate::subagents::parse_codex_rollout_subagent_meta_path;
use crate::transcript_signals::{
    extract_codex_first_line_cwd, extract_transcript_title, titleize,
};

const CLAUDE_CWD_HEAD_BYTES: usize = 128 * 1024;
const MAX_SCAN_DEPTH: usize = 6;

/// One local CLI Agent session discovered on disk across the 7 primary providers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiscoveredCliSession {
    /// Canonical provider id: `claude`, `codex`, `traecli`, `agy`, `cursor`, `gemini`, `opencode`.
    pub provider: String,
    pub session_id: String,
    pub title: String,
    /// Canonical workspace directory path.
    pub workspace_path: String,
    /// Platform-normalized workspace key used for deduplication and whitelist matching.
    pub canonical_key: String,
    /// On-disk transcript file path (or `<opencode.db>#<id>` for OpenCode).
    pub transcript_path: String,
    /// Last modification time in Unix seconds.
    pub last_modified_secs: i64,
    /// Underlying transcript file size in bytes (used for incremental change detection).
    pub file_size: u64,
}

impl DiscoveredCliSession {
    /// Stable external identifier used for deduplicated Cloud Vault upserts.
    pub fn vault_external_id(&self) -> String {
        format!("cli:{}:{}", self.provider, self.session_id)
    }
}

/// One candidate project directory ranked by the canonical unified Adeck sort rule.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RankedProjectDirectory {
    pub path: String,
    pub canonical_key: String,
    /// Disambiguated display label matching `VisualAgentDirectoryCandidate.disambiguatedLabels`.
    pub display_name: String,
    pub session_count: usize,
    pub last_modified_secs: Option<i64>,
    pub providers: Vec<String>,
    pub exists: bool,
}

/// Clean a raw directory path lexically without requiring it to exist on disk.
pub fn normalize_lexical_path(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let path = Path::new(trimmed);
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    let mut s = out.to_string_lossy().into_owned();
    while s.len() > 1 && s.ends_with('/') {
        s.pop();
    }
    s
}

/// Resolve symlinks when the directory exists; otherwise return the lexically cleaned path.
pub fn canonicalize_project_path(raw: &str) -> (String, bool) {
    let cleaned = normalize_lexical_path(raw);
    if cleaned.is_empty() || cleaned.contains('\0') || cleaned.len() > 4_096 {
        return (String::new(), false);
    }
    let pb = PathBuf::from(&cleaned);
    match std::fs::canonicalize(&pb) {
        Ok(canon) => {
            let exists = canon.is_dir();
            let mut s = canon.to_string_lossy().into_owned();
            while s.len() > 1 && s.ends_with('/') {
                s.pop();
            }
            (s, exists)
        }
        Err(_) => (cleaned, false),
    }
}

/// Platform-appropriate normalized comparison key matching macOS `CwdMatch.normalize`.
pub fn normalize_project_key(path: &str) -> String {
    let mut cleaned = normalize_lexical_path(path);
    while cleaned.len() > 1 && cleaned.ends_with('/') {
        cleaned.pop();
    }
    #[cfg(any(target_os = "macos", target_os = "windows"))]
    {
        cleaned.to_lowercase()
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        cleaned
    }
}

/// Returns all equivalent filesystem paths for `raw`: the lexically cleaned path
/// plus its symlink-resolved canonical path when it exists and differs.
///
/// Non-symlink directories return a single element (zero extra scanning cost).
pub fn equivalent_project_paths(raw: &str) -> Vec<String> {
    let lexical = normalize_lexical_path(raw);
    if lexical.is_empty() {
        return Vec::new();
    }
    let mut out = vec![lexical.clone()];
    let (canonical, _) = canonicalize_project_path(&lexical);
    if !canonical.is_empty() && normalize_project_key(&canonical) != normalize_project_key(&lexical) {
        out.push(canonical);
    }
    out
}

/// Returns all normalized comparison keys matching `raw` (both its logical
/// symlink path and its resolved realpath when they differ).
pub fn equivalent_project_keys(raw: &str) -> Vec<String> {
    let mut keys = Vec::new();
    for candidate in equivalent_project_paths(raw) {
        let key = normalize_project_key(&candidate);
        if !key.is_empty() && !keys.contains(&key) {
            keys.push(key);
        }
    }
    keys
}

/// Two-pass folder name disambiguation matching `VisualAgentDirectoryCandidate.disambiguatedLabels`.
pub fn disambiguate_project_labels(paths: &[String]) -> HashMap<String, String> {
    let mut counts_by_leaf: HashMap<String, usize> = HashMap::new();
    for path in paths {
        let leaf = leaf_name(path);
        *counts_by_leaf.entry(leaf.to_lowercase()).or_insert(0) += 1;
    }

    let mut initial_labels: HashMap<String, String> = HashMap::with_capacity(paths.len());
    let mut label_counts: HashMap<String, usize> = HashMap::new();
    for path in paths {
        let leaf = leaf_name(path);
        let label = if counts_by_leaf.get(&leaf.to_lowercase()).copied().unwrap_or(0) <= 1 {
            leaf
        } else if let Some(parent) = Path::new(path)
            .parent()
            .and_then(|p| p.file_name())
            .and_then(|n| n.to_str())
            .filter(|s| !s.is_empty())
        {
            format!("{leaf} · {parent}")
        } else {
            leaf
        };
        *label_counts.entry(label.to_lowercase()).or_insert(0) += 1;
        initial_labels.insert(path.clone(), label);
    }

    let mut final_labels = initial_labels.clone();
    for path in paths {
        let Some(label) = initial_labels.get(path) else {
            continue;
        };
        if label_counts.get(&label.to_lowercase()).copied().unwrap_or(0) <= 1 {
            continue;
        }
        let comps: Vec<&str> = Path::new(path)
            .components()
            .filter_map(|c| match c {
                Component::Normal(os) => os.to_str(),
                _ => None,
            })
            .collect();
        if comps.len() >= 3 {
            let leaf = comps[comps.len() - 1];
            let context = comps[comps.len() - 3..comps.len() - 1].join("/");
            final_labels.insert(path.clone(), format!("{leaf} · {context}"));
        } else {
            final_labels.insert(path.clone(), path.clone());
        }
    }

    final_labels
}

fn leaf_name(path: &str) -> String {
    Path::new(path)
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .unwrap_or_else(|| path.to_string())
}

/// Rank projects using the canonical unified Adeck rule:
///   1. `session_count` DESC
///   2. `last_modified_secs` DESC
///   3. `path` ASC
///
/// Extra paths (such as explicitly whitelisted directories with 0 recorded
/// sessions) are appended after session-backed projects sorted by `path` ASC.
pub fn rank_project_directories(
    sessions: &[DiscoveredCliSession],
    extra_paths: &[String],
    limit: usize,
) -> Vec<RankedProjectDirectory> {
    if limit == 0 {
        return Vec::new();
    }

    struct Aggregate {
        path: String,
        canonical_key: String,
        session_count: usize,
        last_modified_secs: i64,
        providers: BTreeSet<String>,
        exists: bool,
    }

    let mut aggregates: HashMap<String, Aggregate> = HashMap::new();
    for session in sessions {
        if session.canonical_key.is_empty() || session.workspace_path.is_empty() {
            continue;
        }
        let entry = aggregates
            .entry(session.canonical_key.clone())
            .or_insert_with(|| Aggregate {
                path: session.workspace_path.clone(),
                canonical_key: session.canonical_key.clone(),
                session_count: 0,
                last_modified_secs: session.last_modified_secs,
                providers: BTreeSet::new(),
                exists: true,
            });
        entry.session_count += 1;
        if session.last_modified_secs > entry.last_modified_secs {
            entry.last_modified_secs = session.last_modified_secs;
        }
        entry.providers.insert(session.provider.clone());
    }

    let mut ranked: Vec<RankedProjectDirectory> = aggregates
        .into_values()
        .map(|agg| RankedProjectDirectory {
            path: agg.path,
            canonical_key: agg.canonical_key,
            display_name: String::new(),
            session_count: agg.session_count,
            last_modified_secs: Some(agg.last_modified_secs),
            providers: agg.providers.into_iter().collect(),
            exists: agg.exists,
        })
        .collect();

    ranked.sort_by(|lhs, rhs| {
        rhs.session_count
            .cmp(&lhs.session_count)
            .then_with(|| rhs.last_modified_secs.cmp(&lhs.last_modified_secs))
            .then_with(|| lhs.path.cmp(&rhs.path))
    });

    let mut seen_keys: HashSet<String> = ranked.iter().map(|r| r.canonical_key.clone()).collect();
    let mut extras: Vec<RankedProjectDirectory> = Vec::new();
    for raw in extra_paths {
        let (canon, exists) = canonicalize_project_path(raw);
        if canon.is_empty() {
            continue;
        }
        let key = normalize_project_key(&canon);
        if !seen_keys.insert(key.clone()) {
            continue;
        }
        extras.push(RankedProjectDirectory {
            path: canon,
            canonical_key: key,
            display_name: String::new(),
            session_count: 0,
            last_modified_secs: None,
            providers: Vec::new(),
            exists,
        });
    }
    extras.sort_by(|lhs, rhs| lhs.path.cmp(&rhs.path));
    ranked.extend(extras);

    if ranked.len() > limit {
        ranked.truncate(limit);
    }

    let paths: Vec<String> = ranked.iter().map(|r| r.path.clone()).collect();
    let labels = disambiguate_project_labels(&paths);
    for item in &mut ranked {
        item.display_name = labels
            .get(&item.path)
            .cloned()
            .unwrap_or_else(|| leaf_name(&item.path));
    }

    ranked
}

/// Scan local CLI Agent session histories across all 7 primary providers under `home_dir`.
///
/// Only lightweight metadata and bounded head buffers are read so scanning large
/// histories stays fast and bounded in memory.
pub fn scan_local_cli_sessions(
    home_dir: &Path,
    store: &AgentSessionStore,
) -> Vec<DiscoveredCliSession> {
    let mut resolved_cache: HashMap<String, Option<(String, String)>> = HashMap::new();
    let mut sessions = Vec::new();
    let mut seen_keys: HashSet<(String, String)> = HashSet::new();

    scan_claude_sessions(home_dir, store, &mut resolved_cache, &mut seen_keys, &mut sessions);
    scan_rollout_provider(
        "codex",
        &codex_roots(home_dir),
        store,
        &mut resolved_cache,
        &mut seen_keys,
        &mut sessions,
    );
    scan_rollout_provider(
        "traecli",
        &traecli_roots(home_dir),
        store,
        &mut resolved_cache,
        &mut seen_keys,
        &mut sessions,
    );
    scan_agy_sessions(home_dir, store, &mut resolved_cache, &mut seen_keys, &mut sessions);
    scan_cursor_sessions(home_dir, store, &mut resolved_cache, &mut seen_keys, &mut sessions);
    scan_gemini_sessions(home_dir, store, &mut resolved_cache, &mut seen_keys, &mut sessions);
    scan_opencode_sessions(home_dir, store, &mut resolved_cache, &mut seen_keys, &mut sessions);

    sessions.sort_by(|lhs, rhs| {
        rhs.last_modified_secs
            .cmp(&lhs.last_modified_secs)
            .then_with(|| lhs.provider.cmp(&rhs.provider))
            .then_with(|| lhs.session_id.cmp(&rhs.session_id))
    });
    sessions
}

fn resolve_existing_directory(
    raw: &str,
    cache: &mut HashMap<String, Option<(String, String)>>,
) -> Option<(String, String)> {
    if let Some(cached) = cache.get(raw) {
        return cached.clone();
    }
    let trimmed = raw.trim();
    let result = if trimmed.starts_with('/') && !trimmed.contains('\0') && trimmed.len() <= 4_096 {
        let (canon, exists) = canonicalize_project_path(trimmed);
        if exists && !canon.is_empty() {
            let key = normalize_project_key(&canon);
            Some((canon, key))
        } else {
            None
        }
    } else {
        None
    };
    cache.insert(raw.to_string(), result.clone());
    result
}

fn file_mtime_and_size(path: &Path) -> Option<(i64, u64)> {
    let meta = std::fs::metadata(path).ok()?;
    if !meta.is_file() {
        return None;
    }
    let mtime_secs = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    Some((mtime_secs, meta.len()))
}

fn scan_claude_sessions(
    home_dir: &Path,
    store: &AgentSessionStore,
    resolved_cache: &mut HashMap<String, Option<(String, String)>>,
    seen_keys: &mut HashSet<(String, String)>,
    out: &mut Vec<DiscoveredCliSession>,
) {
    let projects_root = home_dir.join(".claude/projects");
    let Ok(project_dirs) = std::fs::read_dir(&projects_root) else {
        return;
    };

    for dir_entry in project_dirs.flatten() {
        let dir_path = dir_entry.path();
        if !dir_path.is_dir() {
            continue;
        }
        let Ok(files) = std::fs::read_dir(&dir_path) else {
            continue;
        };
        for file_entry in files.flatten() {
            let path = file_entry.path();
            let Some(file_name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if file_name.starts_with('.') || !file_name.ends_with(".jsonl") {
                continue;
            }
            let session_id = file_name.trim_end_matches(".jsonl").to_string();
            if session_id.is_empty() || store.is_session_deleted("claude", &session_id) {
                continue;
            }
            let Some((mtime_secs, file_size)) = file_mtime_and_size(&path) else {
                continue;
            };
            if file_size == 0 {
                continue;
            }
            let Some(raw_cwd) = extract_claude_head_cwd(&path) else {
                continue;
            };
            let Some((workspace_path, canonical_key)) =
                resolve_existing_directory(&raw_cwd, resolved_cache)
            else {
                continue;
            };
            if !seen_keys.insert(("claude".to_string(), session_id.clone())) {
                continue;
            }
            let path_str = path.to_string_lossy().into_owned();
            let title = store
                .resolve_title("claude", &session_id, Some(&workspace_path), Some(&path_str), None)
                .map(|t| t.title)
                .unwrap_or_else(|| short_session_fallback(&session_id));
            out.push(DiscoveredCliSession {
                provider: "claude".to_string(),
                session_id,
                title,
                workspace_path,
                canonical_key,
                transcript_path: path_str,
                last_modified_secs: mtime_secs,
                file_size,
            });
        }
    }
}

fn extract_claude_head_cwd(path: &Path) -> Option<String> {
    let file = File::open(path).ok()?;
    let mut reader = BufReader::new(file.take(CLAUDE_CWD_HEAD_BYTES as u64));
    let mut line = String::new();
    for _ in 0..64 {
        line.clear();
        let n = reader.read_line(&mut line).ok()?;
        if n == 0 {
            break;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() || !trimmed.contains("\"cwd\"") {
            continue;
        }
        if let Ok(val) = serde_json::from_str::<Value>(trimmed)
            && let Some(cwd) = val.get("cwd").and_then(Value::as_str)
            && !cwd.trim().is_empty()
        {
            return Some(cwd.trim().to_string());
        }
    }
    None
}

fn codex_roots(home_dir: &Path) -> Vec<PathBuf> {
    let base = std::env::var("CODEX_HOME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home_dir.join(".codex"));
    vec![base.join("sessions"), base.join("archived_sessions")]
}

fn traecli_roots(home_dir: &Path) -> Vec<PathBuf> {
    let base = std::env::var("TRAE_CLI_HOME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home_dir.join(".trae/cli"));
    vec![base.join("sessions"), base.join("archived_sessions")]
}

fn scan_rollout_provider(
    provider: &str,
    roots: &[PathBuf],
    store: &AgentSessionStore,
    resolved_cache: &mut HashMap<String, Option<(String, String)>>,
    seen_keys: &mut HashSet<(String, String)>,
    out: &mut Vec<DiscoveredCliSession>,
) {
    let titles = store.thread_titles(provider, None, None);

    for root in roots {
        if !root.is_dir() {
            continue;
        }
        let mut stack: Vec<(PathBuf, usize)> = vec![(root.clone(), 0)];
        while let Some((dir, depth)) = stack.pop() {
            if depth > MAX_SCAN_DEPTH {
                continue;
            }
            let Ok(entries) = std::fs::read_dir(&dir) else {
                continue;
            };
            for entry in entries.flatten() {
                let path = entry.path();
                let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                    continue;
                };
                if name.starts_with('.') {
                    continue;
                }
                if path.is_dir() {
                    stack.push((path, depth + 1));
                    continue;
                }
                if !name.ends_with(".jsonl") {
                    continue;
                }
                let session_id = extract_rollout_session_id(name);
                if session_id.is_empty() || store.is_session_deleted(provider, &session_id) {
                    continue;
                }
                // Skip Codex subagent rollouts to match macOS AgentSessionScanner.
                if provider == "codex" && store.codex_subagent_metadata(&session_id, None).is_some()
                {
                    continue;
                }
                let Some((mtime_secs, file_size)) = file_mtime_and_size(&path) else {
                    continue;
                };
                if file_size == 0 {
                    continue;
                }
                let Some(raw_cwd) = extract_codex_first_line_cwd(&path) else {
                    continue;
                };
                let Some((workspace_path, canonical_key)) =
                    resolve_existing_directory(&raw_cwd, resolved_cache)
                else {
                    continue;
                };
                if !seen_keys.insert((provider.to_string(), session_id.clone())) {
                    continue;
                }
                let title = titles
                    .get(&session_id)
                    .map(|t| t.title.clone())
                    .unwrap_or_else(|| short_session_fallback(&session_id));
                out.push(DiscoveredCliSession {
                    provider: provider.to_string(),
                    session_id,
                    title,
                    workspace_path,
                    canonical_key,
                    transcript_path: path.to_string_lossy().into_owned(),
                    last_modified_secs: mtime_secs,
                    file_size,
                });
            }
        }
    }
}

fn extract_rollout_session_id(filename: &str) -> String {
    let stem = filename.trim_end_matches(".jsonl");
    let parts: Vec<&str> = stem.split('-').collect();
    // rollout-YYYY-MM-DDThh-mm-ss-{8}-{4}-{4}-{4}-{12}
    if parts.len() >= 11 {
        parts[parts.len() - 5..].join("-")
    } else {
        stem.to_string()
    }
}

fn scan_agy_sessions(
    home_dir: &Path,
    store: &AgentSessionStore,
    resolved_cache: &mut HashMap<String, Option<(String, String)>>,
    seen_keys: &mut HashSet<(String, String)>,
    out: &mut Vec<DiscoveredCliSession>,
) {
    let base = home_dir.join(".gemini/antigravity-cli");
    let db_path = base.join("conversation_summaries.db");
    let Some(rows) = store.antigravity_all_summaries(&db_path) else {
        return;
    };

    for row in rows {
        if row.nesting_depth != 0 || !row.parent_conversation_id.is_empty() {
            continue;
        }
        let Some(raw_cwd) = row.workspace_paths.first().filter(|s| !s.trim().is_empty()) else {
            continue;
        };
        let Some((workspace_path, canonical_key)) =
            resolve_existing_directory(raw_cwd, resolved_cache)
        else {
            continue;
        };
        if !seen_keys.insert(("agy".to_string(), row.conversation_id.clone())) {
            continue;
        }
        let logs_dir = base
            .join("brain")
            .join(&row.conversation_id)
            .join(".system_generated/logs");
        let transcript = crate::transcript_paths::preferred_agy_transcript_path(&logs_dir);
        let (mtime_secs, file_size) = file_mtime_and_size(&transcript).unwrap_or((
            row.last_modified_secs.map(|v| v as i64).unwrap_or(0),
            0,
        ));
        let title = row
            .resolved_title
            .as_deref()
            .and_then(clean_summary_title)
            .unwrap_or_else(|| short_session_fallback(&row.conversation_id));
        out.push(DiscoveredCliSession {
            provider: "agy".to_string(),
            session_id: row.conversation_id,
            title,
            workspace_path,
            canonical_key,
            transcript_path: transcript.to_string_lossy().into_owned(),
            last_modified_secs: mtime_secs,
            file_size,
        });
    }
}

fn scan_cursor_sessions(
    home_dir: &Path,
    store: &AgentSessionStore,
    resolved_cache: &mut HashMap<String, Option<(String, String)>>,
    seen_keys: &mut HashSet<(String, String)>,
    out: &mut Vec<DiscoveredCliSession>,
) {
    let projects_root = home_dir.join(".cursor/projects");
    let Ok(project_dirs) = std::fs::read_dir(&projects_root) else {
        return;
    };

    for proj_entry in project_dirs.flatten() {
        let proj_dir = proj_entry.path();
        if !proj_dir.is_dir() {
            continue;
        }
        let Some(raw_cwd) = read_cursor_workspace_path(&proj_dir) else {
            continue;
        };
        let Some((workspace_path, canonical_key)) =
            resolve_existing_directory(&raw_cwd, resolved_cache)
        else {
            continue;
        };
        let transcripts_dir = proj_dir.join("agent-transcripts");
        let Ok(session_dirs) = std::fs::read_dir(&transcripts_dir) else {
            continue;
        };
        for sess_entry in session_dirs.flatten() {
            let sess_dir = sess_entry.path();
            if !sess_dir.is_dir() {
                continue;
            }
            let Some(session_id) = sess_dir
                .file_name()
                .and_then(|n| n.to_str())
                .filter(|s| !s.starts_with('.') && !s.is_empty())
                .map(ToString::to_string)
            else {
                continue;
            };
            if store.is_session_deleted("cursor", &session_id) {
                continue;
            }
            let transcript = sess_dir.join(format!("{session_id}.jsonl"));
            let Some((mtime_secs, file_size)) = file_mtime_and_size(&transcript) else {
                continue;
            };
            if file_size == 0 || !seen_keys.insert(("cursor".to_string(), session_id.clone())) {
                continue;
            }
            out.push(DiscoveredCliSession {
                provider: "cursor".to_string(),
                session_id: session_id.clone(),
                title: short_session_fallback(&session_id),
                workspace_path: workspace_path.clone(),
                canonical_key: canonical_key.clone(),
                transcript_path: transcript.to_string_lossy().into_owned(),
                last_modified_secs: mtime_secs,
                file_size,
            });
        }
    }
}

fn read_cursor_workspace_path(project_dir: &Path) -> Option<String> {
    let trust_file = project_dir.join(".workspace-trusted");
    let raw = std::fs::read_to_string(trust_file).ok()?;
    let val: Value = serde_json::from_str(&raw).ok()?;
    val.get("workspacePath")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
}

fn scan_gemini_sessions(
    home_dir: &Path,
    store: &AgentSessionStore,
    resolved_cache: &mut HashMap<String, Option<(String, String)>>,
    seen_keys: &mut HashSet<(String, String)>,
    out: &mut Vec<DiscoveredCliSession>,
) {
    let tmp_root = home_dir.join(".gemini/tmp");
    let Ok(project_dirs) = std::fs::read_dir(&tmp_root) else {
        return;
    };

    for proj_entry in project_dirs.flatten() {
        let proj_dir = proj_entry.path();
        if !proj_dir.is_dir() {
            continue;
        }
        let Ok(raw_cwd) = std::fs::read_to_string(proj_dir.join(".project_root")) else {
            continue;
        };
        let raw_cwd = raw_cwd.trim();
        if raw_cwd.is_empty() {
            continue;
        }
        let Some((workspace_path, canonical_key)) =
            resolve_existing_directory(raw_cwd, resolved_cache)
        else {
            continue;
        };
        let chats_dir = proj_dir.join("chats");
        let Ok(files) = std::fs::read_dir(&chats_dir) else {
            continue;
        };
        for file_entry in files.flatten() {
            let path = file_entry.path();
            let Some(file_name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if !file_name.starts_with("session-") || !file_name.ends_with(".json") {
                continue;
            }
            let session_id = file_name
                .trim_start_matches("session-")
                .trim_end_matches(".json")
                .to_string();
            if session_id.is_empty() || store.is_session_deleted("gemini", &session_id) {
                continue;
            }
            let Some((mtime_secs, file_size)) = file_mtime_and_size(&path) else {
                continue;
            };
            if file_size == 0 || !seen_keys.insert(("gemini".to_string(), session_id.clone())) {
                continue;
            }
            out.push(DiscoveredCliSession {
                provider: "gemini".to_string(),
                session_id: session_id.clone(),
                title: short_session_fallback(&session_id),
                workspace_path: workspace_path.clone(),
                canonical_key: canonical_key.clone(),
                transcript_path: path.to_string_lossy().into_owned(),
                last_modified_secs: mtime_secs,
                file_size,
            });
        }
    }
}

fn scan_opencode_sessions(
    home_dir: &Path,
    store: &AgentSessionStore,
    resolved_cache: &mut HashMap<String, Option<(String, String)>>,
    seen_keys: &mut HashSet<(String, String)>,
    out: &mut Vec<DiscoveredCliSession>,
) {
    let db_path = home_dir.join(".local/share/opencode/opencode.db");
    if !db_path.is_file() {
        return;
    }
    let Some(rows) = store.opencode_sessions(Some(&db_path), None, None) else {
        return;
    };
    let db_str = db_path.to_string_lossy().into_owned();
    let db_size = std::fs::metadata(&db_path).map(|m| m.len()).unwrap_or(0);
    for row in rows {
        let Some((workspace_path, canonical_key)) =
            resolve_existing_directory(&row.directory, resolved_cache)
        else {
            continue;
        };
        if !seen_keys.insert(("opencode".to_string(), row.id.clone())) {
            continue;
        }
        let title = if row.title.trim().is_empty() {
            short_session_fallback(&row.id)
        } else {
            row.title.trim().to_string()
        };
        out.push(DiscoveredCliSession {
            provider: "opencode".to_string(),
            session_id: row.id.clone(),
            title,
            workspace_path,
            canonical_key,
            transcript_path: format!("{db_str}#{}", row.id),
            last_modified_secs: row.time_updated_ms / 1000,
            file_size: db_size,
        });
    }
}

/// One Codex or TraeCli rollout session discovered by `scan_rollout_sessions`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScannedRolloutSession {
    pub session_id: String,
    pub title: String,
    pub title_is_summary: bool,
    pub transcript_path: String,
    pub workspace_path: String,
    pub last_modified_secs: f64,
}

/// Scans Codex or TraeCli rollout transcripts from `bases` (or the provider's
/// default `$CODEX_HOME/sessions` / `$TRAE_CLI_HOME/sessions` directories),
/// filtering out subagent rollouts, matching optional `cwd` (normalized), and
/// resolving canonical thread titles from `store` + transcript head.
pub fn scan_rollout_sessions(
    provider: &str,
    bases: Option<&[PathBuf]>,
    cwd: Option<&str>,
    limit: Option<usize>,
    lookback_days: Option<u32>,
    store: &AgentSessionStore,
) -> Vec<ScannedRolloutSession> {
    let canonical = match provider.trim().to_ascii_lowercase().as_str() {
        "traecli" | "trae" | "traecn" | "traex" | "trae-cli" => "traecli",
        _ => "codex",
    };

    let default_bases: Vec<PathBuf> = if let Some(explicit) = bases.filter(|b| !b.is_empty()) {
        explicit.to_vec()
    } else {
        let home = std::env::var("HOME")
            .ok()
            .map(PathBuf::from)
            .unwrap_or_default();
        if canonical == "traecli" {
            let mut roots = Vec::new();
            if let Ok(env) = std::env::var("TRAE_CLI_HOME") {
                let trimmed = env.trim();
                if !trimmed.is_empty() {
                    let expanded = if trimmed == "~" {
                        home.clone()
                    } else if let Some(rest) = trimmed.strip_prefix("~/") {
                        home.join(rest)
                    } else {
                        PathBuf::from(trimmed)
                    };
                    roots.push(expanded.join("sessions"));
                }
            }
            let fallback = home.join(".trae/cli/sessions");
            if !roots.contains(&fallback) {
                roots.push(fallback);
            }
            roots
        } else {
            let base = std::env::var("CODEX_HOME")
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .map(|raw| {
                    if raw == "~" {
                        home.clone()
                    } else if let Some(rest) = raw.strip_prefix("~/") {
                        home.join(rest)
                    } else {
                        PathBuf::from(raw)
                    }
                })
                .unwrap_or_else(|| home.join(".codex"));
            vec![base.join("sessions")]
        }
    };

    let target_cwd_keys: HashSet<String> = cwd
        .map(|raw| equivalent_project_keys(raw).into_iter().collect())
        .unwrap_or_default();
    if cwd.is_some() && target_cwd_keys.is_empty() {
        return Vec::new();
    }

    let thread_titles = store.thread_titles(canonical, None, None);
    let mut records: Vec<ScannedRolloutSession> = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();
    let mut canonical_key_cache: HashMap<String, String> = HashMap::new();
    let scan_cap = limit.map(|l| l.saturating_mul(2).max(l));

    let mut process_file = |path: PathBuf,
                            records: &mut Vec<ScannedRolloutSession>,
                            seen_ids: &mut HashSet<String>| {
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            return;
        };
        if !name.ends_with(".jsonl") || name.starts_with('.') {
            return;
        }
        let Ok(meta) = std::fs::metadata(&path) else {
            return;
        };
        if !meta.is_file() {
            return;
        }
        let session_id = extract_rollout_session_id(name);
        if session_id.is_empty() || store.is_session_deleted(canonical, &session_id) {
            return;
        }
        let Some(recorded_cwd) = extract_codex_first_line_cwd(&path) else {
            return;
        };
        if !target_cwd_keys.is_empty() {
            let recorded_key = normalize_project_key(&recorded_cwd);
            let matched = target_cwd_keys.contains(&recorded_key) || {
                let canon_key = canonical_key_cache
                    .entry(recorded_key)
                    .or_insert_with(|| {
                        let (canon, _) = canonicalize_project_path(&recorded_cwd);
                        normalize_project_key(&canon)
                    });
                target_cwd_keys.contains(canon_key.as_str())
            };
            if !matched {
                return;
            }
        }
        if parse_codex_rollout_subagent_meta_path(&path).is_some() {
            return;
        }
        if !seen_ids.insert(session_id.clone()) {
            return;
        }
        let last_modified_secs = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs_f64())
            .unwrap_or(0.0);

        let (title, title_is_summary) = if let Some(resolved) = thread_titles.get(&session_id) {
            let clean = titleize(&resolved.title);
            (clean, resolved.is_summary)
        } else if let Some(extracted) = extract_transcript_title(canonical, &path) {
            (extracted, false)
        } else {
            (short_session_fallback(&session_id), false)
        };

        records.push(ScannedRolloutSession {
            session_id,
            title,
            title_is_summary,
            transcript_path: path.to_string_lossy().into_owned(),
            workspace_path: recorded_cwd,
            last_modified_secs,
        });
    };

    if !target_cwd_keys.is_empty() {
        let days = lookback_days.unwrap_or(120).min(3650);
        let today = chrono::Local::now().date_naive();
        for base in &default_bases {
            if !base.is_dir() {
                continue;
            }
            let mut visited_any_date_dir = false;
            for days_back in 0..days {
                let Some(date) = today.checked_sub_days(chrono::Days::new(u64::from(days_back)))
                else {
                    continue;
                };
                let dir = base
                    .join(format!("{:04}", date.format("%Y")))
                    .join(format!("{:02}", date.format("%m")))
                    .join(format!("{:02}", date.format("%d")));
                let Ok(entries) = std::fs::read_dir(&dir) else {
                    continue;
                };
                visited_any_date_dir = true;
                for entry in entries.flatten() {
                    process_file(entry.path(), &mut records, &mut seen_ids);
                }
                if let Some(cap) = scan_cap
                    && records.len() >= cap
                {
                    break;
                }
            }
            // Also support flat test fixture directories with `.jsonl` files directly in `base`.
            if !visited_any_date_dir
                && let Ok(entries) = std::fs::read_dir(base)
            {
                for entry in entries.flatten() {
                    let p = entry.path();
                    if p.is_file() {
                        process_file(p, &mut records, &mut seen_ids);
                    }
                }
            }
            if let Some(cap) = scan_cap
                && records.len() >= cap
            {
                break;
            }
        }
    } else {
        for base in &default_bases {
            if !base.is_dir() {
                continue;
            }
            let mut stack: Vec<(PathBuf, usize)> = vec![(base.clone(), 0)];
            while let Some((dir, depth)) = stack.pop() {
                if depth > MAX_SCAN_DEPTH {
                    continue;
                }
                let Ok(entries) = std::fs::read_dir(&dir) else {
                    continue;
                };
                for entry in entries.flatten() {
                    let path = entry.path();
                    let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                        continue;
                    };
                    if name.starts_with('.') {
                        continue;
                    }
                    if path.is_dir() {
                        stack.push((path, depth + 1));
                    } else if name.ends_with(".jsonl") {
                        process_file(path, &mut records, &mut seen_ids);
                    }
                }
            }
        }
    }

    records.sort_by(|a, b| {
        b.last_modified_secs
            .total_cmp(&a.last_modified_secs)
            .then_with(|| a.session_id.cmp(&b.session_id))
    });
    if let Some(lim) = limit
        && records.len() > lim
    {
        records.truncate(lim);
    }
    records
}

fn short_session_fallback(session_id: &str) -> String {
    session_id.chars().take(8).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_session(
        provider: &str,
        id: &str,
        workspace: &str,
        mtime: i64,
    ) -> DiscoveredCliSession {
        DiscoveredCliSession {
            provider: provider.to_string(),
            session_id: id.to_string(),
            title: format!("Session {id}"),
            workspace_path: workspace.to_string(),
            canonical_key: normalize_project_key(workspace),
            transcript_path: format!("/tmp/{id}.jsonl"),
            last_modified_secs: mtime,
            file_size: 128,
        }
    }

    #[test]
    fn ranks_by_session_count_desc_then_last_modified_desc_then_path_asc() {
        let sessions = vec![
            mk_session("claude", "1", "/tmp/work/alpha", 100),
            mk_session("codex", "2", "/tmp/work/beta", 50),
            mk_session("claude", "3", "/tmp/work/beta", 60),
            mk_session("gemini", "4", "/tmp/work/gamma", 200),
            mk_session("claude", "5", "/tmp/work/delta", 200),
        ];

        let ranked = rank_project_directories(&sessions, &[], 20);
        let paths: Vec<&str> = ranked.iter().map(|r| r.path.as_str()).collect();
        // beta has 2 sessions; delta & gamma tie at 1 session & mtime 200 -> delta < gamma; alpha has mtime 100
        assert_eq!(
            paths,
            vec![
                "/tmp/work/beta",
                "/tmp/work/delta",
                "/tmp/work/gamma",
                "/tmp/work/alpha"
            ]
        );
        assert_eq!(ranked[0].session_count, 2);
        assert_eq!(ranked[0].providers, vec!["claude", "codex"]);
    }

    #[test]
    fn disambiguates_duplicate_leaf_names_across_two_passes() {
        let paths = vec![
            "/Users/dev/a/app".to_string(),
            "/Users/dev/b/app".to_string(),
            "/Users/other/a/app".to_string(),
            "/Users/dev/unique".to_string(),
        ];
        let labels = disambiguate_project_labels(&paths);
        assert_eq!(labels.get("/Users/dev/unique").map(String::as_str), Some("unique"));
        assert_eq!(labels.get("/Users/dev/b/app").map(String::as_str), Some("app · b"));
        assert_eq!(labels.get("/Users/dev/a/app").map(String::as_str), Some("app · dev/a"));
        assert_eq!(
            labels.get("/Users/other/a/app").map(String::as_str),
            Some("app · other/a")
        );
    }

    #[test]
    fn scans_claude_codex_cursor_and_gemini_from_synthetic_home() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-proj-scan-{}",
            std::time::SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let home = tmp.join("home");
        let proj_a = tmp.join("projects/repo-a");
        let proj_b = tmp.join("projects/repo-b");
        std::fs::create_dir_all(&proj_a).unwrap();
        std::fs::create_dir_all(&proj_b).unwrap();

        // 1. Claude session in repo-a
        let claude_dir = home.join(".claude/projects/-tmp-repo-a");
        std::fs::create_dir_all(&claude_dir).unwrap();
        std::fs::write(
            claude_dir.join("sess-claude-1.jsonl"),
            format!(
                "{{\"type\":\"user\",\"cwd\":\"{}\",\"message\":{{\"role\":\"user\",\"content\":\"hello\"}}}}\n",
                proj_a.display()
            ),
        )
        .unwrap();

        // 2. Cursor session in repo-a
        let cursor_proj = home.join(".cursor/projects/repo-a");
        let cursor_sess = cursor_proj.join("agent-transcripts/sess-cursor-1");
        std::fs::create_dir_all(&cursor_sess).unwrap();
        std::fs::write(
            cursor_proj.join(".workspace-trusted"),
            format!("{{\"workspacePath\":\"{}\"}}", proj_a.display()),
        )
        .unwrap();
        std::fs::write(
            cursor_sess.join("sess-cursor-1.jsonl"),
            "{\"role\":\"user\",\"text\":\"hi\"}\n",
        )
        .unwrap();

        // 3. Gemini session in repo-b
        let gemini_chats = home.join(".gemini/tmp/hash-b/chats");
        std::fs::create_dir_all(&gemini_chats).unwrap();
        std::fs::write(
            home.join(".gemini/tmp/hash-b/.project_root"),
            proj_b.display().to_string(),
        )
        .unwrap();
        std::fs::write(
            gemini_chats.join("session-gem-1.json"),
            "{\"messages\":[]}",
        )
        .unwrap();

        let store = AgentSessionStore::new();
        let discovered = scan_local_cli_sessions(&home, &store);
        assert!(discovered.len() >= 3);
        let ranked = rank_project_directories(&discovered, &[], 10);
        let (canon_a, _) = canonicalize_project_path(&proj_a.to_string_lossy());
        let (canon_b, _) = canonicalize_project_path(&proj_b.to_string_lossy());
        assert_eq!(ranked[0].path, canon_a);
        assert_eq!(ranked[0].session_count, 2);
        assert_eq!(ranked[1].path, canon_b);
        assert_eq!(ranked[1].session_count, 1);

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[test]
    fn scan_rollout_sessions_matches_symlink_and_realpath_bidirectionally() {
        use std::os::unix::fs::symlink;

        let tmp = std::env::temp_dir().join(format!(
            "adeck-symlink-rollout-{}",
            std::time::SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let real_repo = tmp.join("real/app");
        let link_parent = tmp.join("workspace/repos");
        let symlink_repo = link_parent.join("Android");
        std::fs::create_dir_all(&real_repo).unwrap();
        std::fs::create_dir_all(&link_parent).unwrap();
        symlink(&real_repo, &symlink_repo).unwrap();

        let today = chrono::Local::now().date_naive();
        let sessions_base = tmp.join("codex-sessions");
        let day_dir = sessions_base
            .join(format!("{:04}", today.format("%Y")))
            .join(format!("{:02}", today.format("%m")))
            .join(format!("{:02}", today.format("%d")));
        std::fs::create_dir_all(&day_dir).unwrap();

        let real_str = std::fs::canonicalize(&real_repo)
            .unwrap()
            .to_string_lossy()
            .into_owned();
        let link_str = symlink_repo.to_string_lossy().into_owned();

        std::fs::write(
            day_dir.join("rollout-2026-12-30T10-00-00-11111111-1111-1111-1111-111111111111.jsonl"),
            format!(
                "{{\"type\":\"session_meta\",\"payload\":{{\"cwd\":\"{real_str}\"}}}}\n{{\"type\":\"response_item\",\"payload\":{{\"role\":\"user\",\"content\":\"fix build\"}}}}\n"
            ),
        )
        .unwrap();
        std::fs::write(
            day_dir.join("rollout-2026-12-30T10-05-00-22222222-2222-2222-2222-222222222222.jsonl"),
            format!(
                "{{\"type\":\"session_meta\",\"payload\":{{\"cwd\":\"{link_str}\"}}}}\n{{\"type\":\"response_item\",\"payload\":{{\"role\":\"user\",\"content\":\"add tests\"}}}}\n"
            ),
        )
        .unwrap();

        let store = AgentSessionStore::new();
        let bases = vec![sessions_base];

        // Querying via symlink finds sessions recorded under both realpath and symlink.
        let via_link = scan_rollout_sessions("codex", Some(&bases), Some(&link_str), Some(20), Some(7), &store);
        let link_ids: HashSet<String> = via_link.into_iter().map(|s| s.session_id).collect();
        assert!(link_ids.contains("11111111-1111-1111-1111-111111111111"));
        assert!(link_ids.contains("22222222-2222-2222-2222-222222222222"));

        // Querying via realpath also finds sessions recorded under both paths.
        let via_real = scan_rollout_sessions("codex", Some(&bases), Some(&real_str), Some(20), Some(7), &store);
        let real_ids: HashSet<String> = via_real.into_iter().map(|s| s.session_id).collect();
        assert!(real_ids.contains("11111111-1111-1111-1111-111111111111"));
        assert!(real_ids.contains("22222222-2222-2222-2222-222222222222"));

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
