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
    /// True when the session's first user prompt (or summary title) carries the
    /// AdeckDaemon Bot Coordinator preamble rather than an interactive user turn.
    #[serde(default)]
    pub is_bot_coordinator: bool,
}

/// Returns `true` when `raw` starts with the AdeckDaemon Coordinator system
/// preamble injected at the beginning of Bot Coordinator turns.
pub fn is_bot_coordinator_prompt_text(raw: &str) -> bool {
    let trimmed = raw.trim();
    const PREFIX: &str = "you are adeckdaemon coordinator";
    trimmed
        .get(..PREFIX.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(PREFIX))
}

/// Returns `true` when `path` contains strict AdeckDaemon-managed Bot directory
/// segments (`~/.adeck/{daemon,daemon-debug}/{bot,runtime-homes,worktrees}` or
/// `~/.adeck/adeck-daemon/runtime-homes`), never substring-matching `"bot"` on
/// user repository names.
pub fn has_adeck_bot_path_segments(path: &Path) -> bool {
    let comps: Vec<String> = path
        .components()
        .filter_map(|c| match c {
            Component::Normal(os) => Some(os.to_string_lossy().to_ascii_lowercase()),
            _ => None,
        })
        .collect();
    for window in comps.windows(3) {
        if window[0] == ".adeck" {
            let is_daemon_profile = window[1] == "daemon" || window[1] == "daemon-debug";
            let is_managed_leaf = matches!(
                window[2].as_str(),
                "bot" | "runtime-homes" | "worktrees"
            );
            if is_daemon_profile && is_managed_leaf {
                return true;
            }
            if window[1] == "adeck-daemon" && window[2] == "runtime-homes" {
                return true;
            }
        }
    }
    false
}

/// Authoritative matcher identifying CLI sessions produced by AdeckDaemon Bot
/// executions (Coordinator runs and worker dispatches) so they are excluded from
/// interactive Agent History Session listings across all clients.
#[derive(Debug, Clone, Default)]
pub struct BotExecutionExclusionMatcher {
    pub bot_cli_session_ids: HashSet<String>,
    pub managed_roots: Vec<PathBuf>,
}

impl BotExecutionExclusionMatcher {
    pub fn new(
        bot_cli_session_ids: HashSet<String>,
        data_dir: &Path,
        home_dir: &Path,
    ) -> Self {
        let mut managed_roots = Vec::new();
        let mut push_root = |p: PathBuf| {
            if !p.as_os_str().is_empty() {
                if let Ok(canon) = std::fs::canonicalize(&p)
                    && !managed_roots.contains(&canon)
                {
                    managed_roots.push(canon);
                }
                if !managed_roots.contains(&p) {
                    managed_roots.push(p);
                }
            }
        };

        for sub in ["bot", "runtime-homes", "worktrees"] {
            push_root(data_dir.join(sub));
        }
        if !home_dir.as_os_str().is_empty() {
            for profile in ["daemon", "daemon-debug"] {
                for sub in ["bot", "runtime-homes", "worktrees"] {
                    push_root(home_dir.join(".adeck").join(profile).join(sub));
                }
            }
            push_root(home_dir.join(".adeck").join("adeck-daemon").join("runtime-homes"));
        }

        Self {
            bot_cli_session_ids,
            managed_roots,
        }
    }

    pub fn is_managed_bot_path(&self, raw: &str) -> bool {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return false;
        }
        let file_part = trimmed.split_once('#').map(|(p, _)| p).unwrap_or(trimmed);
        let path = Path::new(file_part);
        if self.managed_roots.iter().any(|root| path.starts_with(root)) {
            return true;
        }
        if let Ok(canon) = std::fs::canonicalize(path)
            && self.managed_roots.iter().any(|root| canon.starts_with(root))
        {
            return true;
        }
        has_adeck_bot_path_segments(path)
    }

    pub fn matches_id_or_paths(
        &self,
        session_id: &str,
        workspace_path: &str,
        transcript_path: &str,
    ) -> bool {
        let sid = session_id.trim();
        if !sid.is_empty() && self.bot_cli_session_ids.contains(sid) {
            return true;
        }
        self.is_managed_bot_path(workspace_path) || self.is_managed_bot_path(transcript_path)
    }

    pub fn matches(
        &self,
        session_id: &str,
        workspace_path: &str,
        transcript_path: &str,
        title: &str,
    ) -> bool {
        self.matches_id_or_paths(session_id, workspace_path, transcript_path)
            || is_bot_coordinator_prompt_text(title)
    }

    /// Returns `true` when an Antigravity summary row represents a Bot execution
    /// (by tracked CLI session ID, managed Bot workspace path, or Coordinator
    /// prompt in `title`, `preview`, or `resolved_title`).
    pub fn matches_antigravity_row(
        &self,
        row: &crate::session_store::AntigravitySummaryRow,
    ) -> bool {
        let sid = row.conversation_id.trim();
        if !sid.is_empty() && self.bot_cli_session_ids.contains(sid) {
            return true;
        }
        if row
            .workspace_paths
            .iter()
            .any(|ws| self.is_managed_bot_path(ws))
        {
            return true;
        }
        row.title
            .as_deref()
            .is_some_and(is_bot_coordinator_prompt_text)
            || row
                .preview
                .as_deref()
                .is_some_and(is_bot_coordinator_prompt_text)
            || row
                .resolved_title
                .as_deref()
                .is_some_and(is_bot_coordinator_prompt_text)
    }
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
        if session.canonical_key.is_empty()
            || session.workspace_path.is_empty()
            || session.is_bot_coordinator
            || has_adeck_bot_path_segments(Path::new(&session.workspace_path))
            || has_adeck_bot_path_segments(Path::new(&session.transcript_path))
        {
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
            let Some((raw_cwd, head_is_bot_coordinator)) = extract_claude_head_info(&path) else {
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
            let is_bot_coordinator =
                head_is_bot_coordinator || is_bot_coordinator_prompt_text(&title);
            out.push(DiscoveredCliSession {
                provider: "claude".to_string(),
                session_id,
                title,
                workspace_path,
                canonical_key,
                transcript_path: path_str,
                last_modified_secs: mtime_secs,
                file_size,
                is_bot_coordinator,
            });
        }
    }
}

fn extract_claude_head_info(path: &Path) -> Option<(String, bool)> {
    let file = File::open(path).ok()?;
    let mut reader = BufReader::new(file.take(CLAUDE_CWD_HEAD_BYTES as u64));
    let mut line = String::new();
    let mut cwd: Option<String> = None;
    let mut first_user_is_bot: Option<bool> = None;
    for _ in 0..64 {
        line.clear();
        let n = reader.read_line(&mut line).ok()?;
        if n == 0 {
            break;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let needs_cwd = cwd.is_none() && trimmed.contains("\"cwd\"");
        let needs_user = first_user_is_bot.is_none() && trimmed.contains("\"user\"");
        if !needs_cwd && !needs_user {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        if cwd.is_none()
            && let Some(found) = val.get("cwd").and_then(Value::as_str)
            && !found.trim().is_empty()
        {
            cwd = Some(found.trim().to_string());
        }
        if first_user_is_bot.is_none()
            && val.get("type").and_then(Value::as_str) == Some("user")
            && val.get("isMeta").and_then(Value::as_bool) != Some(true)
            && val.get("isSidechain").and_then(Value::as_bool) != Some(true)
            && let Some(first_text) = extract_claude_user_text(&val)
        {
            first_user_is_bot = Some(is_bot_coordinator_prompt_text(&first_text));
        }
        if cwd.is_some() && first_user_is_bot.is_some() {
            break;
        }
    }
    cwd.map(|c| (c, first_user_is_bot.unwrap_or(false)))
}

fn extract_claude_user_text(val: &Value) -> Option<String> {
    let content = val
        .get("message")
        .and_then(|m| m.get("content"))
        .or_else(|| val.get("content"))?;
    if let Some(s) = content.as_str() {
        let trimmed = s.trim();
        return (!trimmed.is_empty()).then(|| trimmed.to_string());
    }
    if let Some(arr) = content.as_array() {
        for block in arr {
            if block.get("type").and_then(Value::as_str) == Some("text")
                && let Some(s) = block.get("text").and_then(Value::as_str)
                && !s.trim().is_empty()
            {
                return Some(s.trim().to_string());
            }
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
                let resolved_title = titles.get(&session_id).map(|t| t.title.clone());
                let is_bot_coordinator = resolved_title
                    .as_deref()
                    .map(is_bot_coordinator_prompt_text)
                    .unwrap_or_else(|| {
                        extract_transcript_title(provider, &path)
                            .as_deref()
                            .is_some_and(is_bot_coordinator_prompt_text)
                    });
                let title = resolved_title.unwrap_or_else(|| short_session_fallback(&session_id));
                out.push(DiscoveredCliSession {
                    provider: provider.to_string(),
                    session_id,
                    title,
                    workspace_path,
                    canonical_key,
                    transcript_path: path.to_string_lossy().into_owned(),
                    last_modified_secs: mtime_secs,
                    file_size,
                    is_bot_coordinator,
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
        let is_bot_coordinator = is_bot_coordinator_prompt_text(&title)
            || row
                .title
                .as_deref()
                .is_some_and(is_bot_coordinator_prompt_text)
            || row
                .preview
                .as_deref()
                .is_some_and(is_bot_coordinator_prompt_text);
        out.push(DiscoveredCliSession {
            provider: "agy".to_string(),
            session_id: row.conversation_id,
            title,
            workspace_path,
            canonical_key,
            transcript_path: transcript.to_string_lossy().into_owned(),
            last_modified_secs: mtime_secs,
            file_size,
            is_bot_coordinator,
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
                is_bot_coordinator: false,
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
                is_bot_coordinator: false,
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
        let is_bot_coordinator = is_bot_coordinator_prompt_text(&title);
        out.push(DiscoveredCliSession {
            provider: "opencode".to_string(),
            session_id: row.id.clone(),
            title,
            workspace_path,
            canonical_key,
            transcript_path: format!("{db_str}#{}", row.id),
            last_modified_secs: row.time_updated_ms / 1000,
            file_size: db_size,
            is_bot_coordinator,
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
    scan_rollout_sessions_filtered(provider, bases, cwd, limit, lookback_days, store, None)
}

/// Scans Codex or TraeCli rollout transcripts while applying an optional
/// `BotExecutionExclusionMatcher` BEFORE `scan_cap` and `limit` truncation so
/// Bot executions never appear in interactive Agent History Sessions or crowd
/// out real user sessions.
pub fn scan_rollout_sessions_filtered(
    provider: &str,
    bases: Option<&[PathBuf]>,
    cwd: Option<&str>,
    limit: Option<usize>,
    lookback_days: Option<u32>,
    store: &AgentSessionStore,
    exclusion: Option<&BotExecutionExclusionMatcher>,
) -> Vec<ScannedRolloutSession> {
    if let Some(ex) = exclusion
        && let Some(target_cwd) = cwd
        && ex.is_managed_bot_path(target_cwd)
    {
        return Vec::new();
    }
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
        let path_str = path.to_string_lossy().into_owned();
        if let Some(ex) = exclusion
            && ex.matches_id_or_paths(&session_id, &recorded_cwd, &path_str)
        {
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
        if exclusion.is_some()
            && (is_bot_coordinator_prompt_text(&title)
                || (title_is_summary
                    && extract_transcript_title(canonical, &path)
                        .as_deref()
                        .is_some_and(is_bot_coordinator_prompt_text)))
        {
            return;
        }

        records.push(ScannedRolloutSession {
            session_id,
            title,
            title_is_summary,
            transcript_path: path_str,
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

/// Canonical watch root directory for a CLI Agent provider on this machine.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderWatchRoot {
    pub source: String,
    pub path: String,
}

/// Returns the canonical transcript / session watch roots for all supported CLI
/// providers under `home_dir` (respecting `CODEX_HOME`, `TRAE_CLI_HOME`, and
/// `CLINE_DIR`). Upper layers query this from `AdeckDaemon` instead of hardcoding
/// provider directory paths.
pub fn provider_watch_roots(home_dir: &Path) -> Vec<ProviderWatchRoot> {
    let mut roots: Vec<ProviderWatchRoot> = Vec::new();
    let push = |out: &mut Vec<ProviderWatchRoot>, source: &str, path: PathBuf| {
        if let Some(s) = path.to_str()
            && !s.is_empty()
        {
            out.push(ProviderWatchRoot {
                source: source.to_string(),
                path: s.to_string(),
            });
        }
    };

    push(&mut roots, "claude", home_dir.join(".claude/projects"));
    if let Some(codex_sessions) = codex_roots(home_dir).into_iter().next() {
        push(&mut roots, "codex", codex_sessions);
    }
    if let Some(trae_sessions) = traecli_roots(home_dir).into_iter().next() {
        push(&mut roots, "traecli", trae_sessions);
    }
    push(&mut roots, "gemini", home_dir.join(".gemini/tmp"));
    push(
        &mut roots,
        "agy",
        home_dir.join(".gemini/antigravity-cli/brain"),
    );
    push(&mut roots, "qoder", home_dir.join(".qoder/projects"));
    push(&mut roots, "codebuddy", home_dir.join(".codebuddy/projects"));
    push(&mut roots, "droid", home_dir.join(".factory/sessions"));
    push(&mut roots, "cursor", home_dir.join(".cursor/projects"));
    push(&mut roots, "copilot", home_dir.join(".copilot/session-state"));
    push(&mut roots, "opencode", home_dir.join(".local/share/opencode"));
    push(&mut roots, "kimi", home_dir.join(".kimi/sessions"));

    let cline_base = std::env::var("CLINE_DIR")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home_dir.join(".cline/data"));
    push(&mut roots, "cline", cline_base.join("state"));
    push(&mut roots, "cline", cline_base.join("tasks"));

    roots
}

/// Canonical session catalog row returned by `/v1/agent-core/sessions/catalog`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CatalogSessionRecord {
    pub provider: String,
    pub session_id: String,
    pub title: String,
    pub title_is_summary: bool,
    pub transcript_path: String,
    pub workspace_path: String,
    pub last_modified_secs: f64,
}

fn claude_project_dir_encoded(cwd: &str) -> String {
    cwd.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' {
                c
            } else {
                '-'
            }
        })
        .collect()
}

fn app_project_dir_encoded(cwd: &str) -> String {
    let trimmed = cwd.trim_start_matches('/');
    trimmed
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect()
}

fn file_mtime_secs_f64(path: &Path) -> Option<f64> {
    let meta = std::fs::metadata(path).ok()?;
    if !meta.is_file() || meta.len() == 0 {
        return None;
    }
    let dur = meta.modified().ok()?.duration_since(UNIX_EPOCH).ok()?;
    Some(dur.as_secs_f64())
}

/// Canonical bare-SSH Python session discovery script served by `AdeckDaemon`
/// so desktop clients never hardcode remote CLI transcript directory layouts.
pub const REMOTE_SSH_SESSION_SCAN_SCRIPT: &str = r#"import glob, json, os, re, sys
raw_cwd = sys.argv[1]
limit = int(sys.argv[2])
cwd = os.path.realpath(os.path.expanduser(raw_cwd))
home = os.path.expanduser("~")
results = []

def clean_title(text):
    if not text:
        return ""
    text = re.sub(r"\s+", " ", str(text)).strip()
    return text[:160]

def is_bot_coordinator_text(text):
    if not text:
        return False
    return str(text).strip().lower().startswith("you are adeckdaemon coordinator")

def is_bot_managed_path(raw_path):
    if not raw_path:
        return False
    file_part = str(raw_path).split('#', 1)[0].strip()
    if not file_part:
        return False
    comps = [c.lower() for c in file_part.replace("\\", "/").split("/") if c]
    for i in range(len(comps) - 2):
        if comps[i] == ".adeck":
            profile, leaf = comps[i + 1], comps[i + 2]
            if profile in ("daemon", "daemon-debug") and leaf in ("bot", "runtime-homes", "worktrees"):
                return True
            if profile == "adeck-daemon" and leaf == "runtime-homes":
                return True
    return False

if is_bot_managed_path(cwd):
    sys.exit(0)

def claude_meta(path):
    title = ""
    summary_title = ""
    first_user_text = ""
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            first_lines = []
            for _ in range(40):
                line = fh.readline()
                if not line:
                    break
                first_lines.append(line)
        for line in first_lines:
            if not line.strip().startswith("{"):
                continue
            try:
                obj = json.loads(line)
            except Exception:
                continue
            t = obj.get("type")
            if not summary_title and t == "summary" and obj.get("summary"):
                summary_title = clean_title(obj["summary"])
            if not summary_title and t == "ai-title" and obj.get("aiTitle"):
                summary_title = clean_title(obj["aiTitle"])
            if t == "user" and not first_user_text and not obj.get("isMeta") and not obj.get("isSidechain"):
                msg = obj.get("message")
                if isinstance(msg, dict):
                    content = msg.get("content")
                    if isinstance(content, str) and not content.startswith("<"):
                        first_user_text = clean_title(content)
                    elif isinstance(content, list):
                        for part in content:
                            if isinstance(part, dict) and part.get("type") == "text":
                                txt = part.get("text", "")
                                if txt and not txt.startswith("<"):
                                    first_user_text = clean_title(txt)
                                    break
        if summary_title:
            return summary_title, True, is_bot_coordinator_text(first_user_text) or is_bot_coordinator_text(summary_title)
        title = first_user_text
        try:
            size = os.path.getsize(path)
            if size > 0:
                with open(path, "rb") as fh:
                    fh.seek(max(0, size - 16384))
                    tail = fh.read().decode("utf-8", errors="replace")
                for line in reversed(tail.splitlines()):
                    if "ai-title" in line or '"summary"' in line:
                        try:
                            obj = json.loads(line)
                        except Exception:
                            continue
                        if obj.get("type") == "ai-title" and obj.get("aiTitle"):
                            s = clean_title(obj["aiTitle"])
                            return s, True, is_bot_coordinator_text(first_user_text) or is_bot_coordinator_text(s)
                        if obj.get("type") == "summary" and obj.get("summary"):
                            s = clean_title(obj["summary"])
                            return s, True, is_bot_coordinator_text(first_user_text) or is_bot_coordinator_text(s)
        except OSError:
            pass
    except OSError:
        pass
    return title, False, is_bot_coordinator_text(first_user_text) or is_bot_coordinator_text(title)

# 1. Claude Code sessions
encoded = re.sub(r"[^A-Za-z0-9-]", "-", cwd)
claude_dir = os.path.join(home, ".claude", "projects", encoded)
if os.path.isdir(claude_dir):
    cand = []
    try:
        with os.scandir(claude_dir) as it:
            for e in it:
                if not e.name.endswith(".jsonl") or e.name.startswith("agent-"):
                    continue
                try:
                    st = e.stat()
                    if st.st_size > 0:
                        cand.append((st.st_mtime, e.name[:-6], e.path))
                except OSError:
                    continue
    except OSError:
        pass
    cand.sort(key=lambda x: x[0], reverse=True)
    matched_claude = 0
    for mtime, sid, path in cand:
        if matched_claude >= limit:
            break
        if is_bot_managed_path(path):
            continue
        title, is_summary, is_bot = claude_meta(path)
        if is_bot:
            continue
        results.append((mtime, "claude", sid, "1" if is_summary else "0", title or sid[:8], path))
        matched_claude += 1

# 2. Codex sessions
codex_root = os.path.join(home, ".codex", "sessions")
if os.path.isdir(codex_root):
    codex_files = []
    for p in glob.glob(os.path.join(codex_root, "*", "*", "*", "*.jsonl")):
        try:
            st = os.stat(p)
            if st.st_size > 0:
                codex_files.append((st.st_mtime, p))
        except OSError:
            continue
    codex_files.sort(key=lambda x: x[0], reverse=True)
    matched = 0
    for mtime, path in codex_files[:400]:
        if matched >= limit:
            break
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                first = fh.readline()
                if not first or '"subagent"' in first:
                    continue
                meta = json.loads(first)
                payload = meta.get("payload") or {}
                rec_cwd = payload.get("cwd") or ""
                if not rec_cwd or is_bot_managed_path(rec_cwd) or is_bot_managed_path(path):
                    continue
                if os.path.realpath(os.path.expanduser(rec_cwd)) != cwd:
                    continue
                sid = payload.get("id") or os.path.basename(path)[:-6]
                title = ""
                for _ in range(30):
                    line = fh.readline()
                    if not line:
                        break
                    if '"user_message"' in line or '"role":"user"' in line or '"role": "user"' in line:
                        try:
                            obj = json.loads(line)
                        except Exception:
                            continue
                        p2 = obj.get("payload") or {}
                        if p2.get("type") == "user_message" and p2.get("message"):
                            title = clean_title(p2["message"])
                            break
                if is_bot_coordinator_text(title):
                    continue
                results.append((mtime, "codex", sid, "0", title or sid[:8], path))
                matched += 1
        except Exception:
            continue

# 3. Antigravity (`agy`) sessions
agy_root = os.path.join(home, ".gemini", "antigravity-cli")
agy_db = os.path.join(agy_root, "conversation_summaries.db")
if os.path.isfile(agy_db):
    try:
        import sqlite3
        from urllib.parse import urlparse, unquote
        try:
            conn = sqlite3.connect(agy_db, timeout=1.0)
            conn.execute("PRAGMA query_only = ON")
        except Exception:
            conn = sqlite3.connect(f"file:{agy_db}?mode=ro", uri=True)
        try:
            cur = conn.execute(
                "SELECT conversation_id, title, preview, workspace_uris, parent_conversation_id, nesting_depth "
                "FROM conversation_summaries ORDER BY last_modified_time DESC LIMIT 200"
            )
            matched_agy = 0
            for sid, title, preview, raw_uris, parent_id, depth in cur.fetchall():
                if matched_agy >= limit:
                    break
                if not sid or parent_id or (depth or 0) > 0:
                    continue
                try:
                    uris = json.loads(raw_uris or "[]")
                except Exception:
                    uris = []
                if is_bot_coordinator_text(title) or is_bot_coordinator_text(preview):
                    continue
                ws_match = False
                has_bot_ws = False
                for uri in uris:
                    if not isinstance(uri, str):
                        continue
                    ws_path = unquote(urlparse(uri).path) if uri.startswith("file://") else uri
                    if is_bot_managed_path(ws_path):
                        has_bot_ws = True
                        break
                    if ws_path and os.path.realpath(os.path.expanduser(ws_path)) == cwd:
                        ws_match = True
                if has_bot_ws or not ws_match:
                    continue
                logs_dir = os.path.join(agy_root, "brain", sid, ".system_generated", "logs")
                full_tpath = os.path.join(logs_dir, "transcript_full.jsonl")
                tpath = full_tpath if os.path.isfile(full_tpath) else os.path.join(logs_dir, "transcript.jsonl")
                if not os.path.isfile(tpath) or is_bot_managed_path(tpath):
                    continue
                try:
                    mtime = os.path.getmtime(tpath)
                except OSError:
                    continue
                cleaned = clean_title(title)
                is_sum = bool(cleaned and cleaned.lower() != "(untitled)")
                label = cleaned if is_sum else (clean_title(preview) or sid[:8])
                if is_bot_coordinator_text(label):
                    continue
                results.append((mtime, "agy", sid, "1" if is_sum else "0", label, tpath))
                matched_agy += 1
        finally:
            conn.close()
    except Exception:
        pass

results.sort(key=lambda x: x[0], reverse=True)
out = []
for mtime, src, sid, is_sum, title, path in results[:limit]:
    safe_title = title.replace("\t", " ").replace("\0", " ")
    out.append(f"{src}\t{sid}\t{mtime:.3f}\t{is_sum}\t{safe_title}\t{path}")
sys.stdout.write("\0".join(out))
"#;

/// Scans CLI Agent sessions for one canonical provider (or all 7 providers when
/// `provider` is `None`), optionally filtered to `cwd`, `after_epoch_secs`, and
/// bounded by `limit`. Uses fast per-project directory lookups when `cwd` is
/// supplied so macOS sidebars and HUD process matchers remain instantaneous.
pub fn scan_provider_sessions(
    home_dir: &Path,
    provider: Option<&str>,
    cwd: Option<&str>,
    limit: Option<usize>,
    after_epoch_secs: Option<f64>,
    store: &AgentSessionStore,
) -> Vec<CatalogSessionRecord> {
    scan_provider_sessions_filtered(home_dir, provider, cwd, limit, after_epoch_secs, store, None)
}

/// Scans CLI Agent sessions across providers while applying an optional
/// `BotExecutionExclusionMatcher` BEFORE per-provider and final `limit`
/// truncation so Bot execution runs are excluded cleanly without starving
/// interactive user sessions.
pub fn scan_provider_sessions_filtered(
    home_dir: &Path,
    provider: Option<&str>,
    cwd: Option<&str>,
    limit: Option<usize>,
    after_epoch_secs: Option<f64>,
    store: &AgentSessionStore,
    exclusion: Option<&BotExecutionExclusionMatcher>,
) -> Vec<CatalogSessionRecord> {
    if let Some(ex) = exclusion
        && let Some(target_cwd) = cwd
        && ex.is_managed_bot_path(target_cwd)
    {
        return Vec::new();
    }
    let normalized_provider = provider
        .map(crate::transcript_paths::canonical_transcript_provider)
        .filter(|s| !s.is_empty());
    let providers: Vec<&str> = match normalized_provider.as_deref() {
        Some("claude") => vec!["claude"],
        Some("codex") => vec!["codex"],
        Some("traecli") => vec!["traecli"],
        Some("agy") => vec!["agy"],
        Some("cursor") => vec!["cursor"],
        Some("gemini") => vec!["gemini"],
        Some("opencode") => vec!["opencode"],
        Some(_) => return Vec::new(),
        None => vec![
            "claude", "codex", "traecli", "agy", "cursor", "gemini", "opencode",
        ],
    };

    let mut out: Vec<CatalogSessionRecord> = Vec::new();
    for prov in providers {
        match prov {
            "claude" => scan_claude_catalog(
                home_dir,
                cwd,
                limit,
                after_epoch_secs,
                store,
                exclusion,
                &mut out,
            ),
            "codex" | "traecli" => {
                let rows = scan_rollout_sessions_filtered(
                    prov,
                    None,
                    cwd,
                    limit,
                    None,
                    store,
                    exclusion,
                );
                for row in rows {
                    if let Some(after) = after_epoch_secs
                        && row.last_modified_secs < after
                    {
                        continue;
                    }
                    out.push(CatalogSessionRecord {
                        provider: prov.to_string(),
                        session_id: row.session_id,
                        title: row.title,
                        title_is_summary: row.title_is_summary,
                        transcript_path: row.transcript_path,
                        workspace_path: row.workspace_path,
                        last_modified_secs: row.last_modified_secs,
                    });
                }
            }
            "agy" => scan_agy_catalog(
                home_dir,
                cwd,
                limit,
                after_epoch_secs,
                store,
                exclusion,
                &mut out,
            ),
            "cursor" => scan_cursor_catalog(
                home_dir,
                cwd,
                limit,
                after_epoch_secs,
                store,
                exclusion,
                &mut out,
            ),
            "gemini" => scan_gemini_catalog(
                home_dir,
                cwd,
                limit,
                after_epoch_secs,
                store,
                exclusion,
                &mut out,
            ),
            "opencode" => {
                let query_limit = if exclusion.is_some() { None } else { limit };
                let rows = store
                    .opencode_sessions(None, cwd, query_limit)
                    .unwrap_or_default();
                let mut matched = 0usize;
                for row in rows {
                    let mtime = row.time_updated_ms as f64 / 1000.0;
                    if let Some(after) = after_epoch_secs
                        && mtime < after
                    {
                        continue;
                    }
                    let is_summary = !row.title.trim().is_empty();
                    let title = if is_summary {
                        row.title.trim().to_string()
                    } else {
                        short_session_fallback(&row.id)
                    };
                    if let Some(ex) = exclusion
                        && ex.matches(&row.id, &row.directory, &row.transcript_path, &title)
                    {
                        continue;
                    }
                    out.push(CatalogSessionRecord {
                        provider: "opencode".to_string(),
                        session_id: row.id,
                        title,
                        title_is_summary: is_summary,
                        transcript_path: row.transcript_path,
                        workspace_path: row.directory,
                        last_modified_secs: mtime,
                    });
                    matched += 1;
                    if let Some(lim) = limit
                        && matched >= lim
                    {
                        break;
                    }
                }
            }
            _ => {}
        }
    }

    out.sort_by(|a, b| {
        b.last_modified_secs
            .total_cmp(&a.last_modified_secs)
            .then_with(|| a.provider.cmp(&b.provider))
            .then_with(|| a.session_id.cmp(&b.session_id))
    });
    if let Some(lim) = limit
        && out.len() > lim
    {
        out.truncate(lim);
    }
    out
}

fn scan_claude_catalog(
    home_dir: &Path,
    cwd: Option<&str>,
    limit: Option<usize>,
    after_epoch_secs: Option<f64>,
    store: &AgentSessionStore,
    exclusion: Option<&BotExecutionExclusionMatcher>,
    out: &mut Vec<CatalogSessionRecord>,
) {
    let projects_root = home_dir.join(".claude/projects");
    if !projects_root.is_dir() {
        return;
    }

    let mut seen_ids: HashSet<String> = HashSet::new();
    let mut candidates: Vec<(f64, String, PathBuf, String, Option<bool>)> = Vec::new();

    if let Some(target_cwd) = cwd.filter(|s| !s.trim().is_empty()) {
        for eq_path in equivalent_project_paths(target_cwd) {
            let dir = projects_root.join(claude_project_dir_encoded(&eq_path));
            let Ok(entries) = std::fs::read_dir(&dir) else {
                continue;
            };
            for entry in entries.flatten() {
                let path = entry.path();
                let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                    continue;
                };
                if name.starts_with('.') || name.starts_with("agent-") || !name.ends_with(".jsonl")
                {
                    continue;
                }
                let sid = name.trim_end_matches(".jsonl").to_string();
                if sid.is_empty()
                    || store.is_session_deleted("claude", &sid)
                    || !seen_ids.insert(sid.clone())
                {
                    continue;
                }
                let Some(mtime) = file_mtime_secs_f64(&path) else {
                    continue;
                };
                if let Some(after) = after_epoch_secs
                    && mtime < after
                {
                    continue;
                }
                candidates.push((mtime, sid, path, eq_path.clone(), None));
            }
        }
    } else if let Ok(project_dirs) = std::fs::read_dir(&projects_root) {
        for dir_entry in project_dirs.flatten() {
            let dir_path = dir_entry.path();
            if !dir_path.is_dir() {
                continue;
            }
            let Ok(entries) = std::fs::read_dir(&dir_path) else {
                continue;
            };
            for entry in entries.flatten() {
                let path = entry.path();
                let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                    continue;
                };
                if name.starts_with('.') || name.starts_with("agent-") || !name.ends_with(".jsonl")
                {
                    continue;
                }
                let sid = name.trim_end_matches(".jsonl").to_string();
                if sid.is_empty()
                    || store.is_session_deleted("claude", &sid)
                    || !seen_ids.insert(sid.clone())
                {
                    continue;
                }
                let Some(mtime) = file_mtime_secs_f64(&path) else {
                    continue;
                };
                if let Some(after) = after_epoch_secs
                    && mtime < after
                {
                    continue;
                }
                let Some((raw_cwd, head_is_bot)) = extract_claude_head_info(&path) else {
                    continue;
                };
                candidates.push((mtime, sid, path, raw_cwd, Some(head_is_bot)));
            }
        }
    }

    candidates.sort_by(|a, b| b.0.total_cmp(&a.0));

    let mut matched = 0usize;
    for (mtime, sid, path, workspace_path, head_is_bot_opt) in candidates {
        let path_str = path.to_string_lossy().into_owned();
        if let Some(ex) = exclusion
            && (head_is_bot_opt == Some(true)
                || ex.matches_id_or_paths(&sid, &workspace_path, &path_str))
        {
            continue;
        }
        let resolved = store.resolve_title(
            "claude",
            &sid,
            Some(&workspace_path),
            Some(&path_str),
            None,
        );
        let (title, title_is_summary) = match resolved {
            Some(t) => (t.title, t.is_summary),
            None => (
                extract_transcript_title("claude", &path)
                    .unwrap_or_else(|| short_session_fallback(&sid)),
                false,
            ),
        };
        if exclusion.is_some() {
            let first_user_is_bot = head_is_bot_opt.unwrap_or_else(|| {
                extract_claude_head_info(&path)
                    .map(|(_, is_bot)| is_bot)
                    .unwrap_or(false)
            });
            if first_user_is_bot || is_bot_coordinator_prompt_text(&title) {
                continue;
            }
        }
        out.push(CatalogSessionRecord {
            provider: "claude".to_string(),
            session_id: sid,
            title,
            title_is_summary,
            transcript_path: path_str,
            workspace_path,
            last_modified_secs: mtime,
        });
        matched += 1;
        if let Some(lim) = limit
            && matched >= lim
        {
            break;
        }
    }
}

fn scan_agy_catalog(
    home_dir: &Path,
    cwd: Option<&str>,
    limit: Option<usize>,
    after_epoch_secs: Option<f64>,
    store: &AgentSessionStore,
    exclusion: Option<&BotExecutionExclusionMatcher>,
    out: &mut Vec<CatalogSessionRecord>,
) {
    let base = home_dir.join(".gemini/antigravity-cli");
    let db_path = base.join("conversation_summaries.db");
    let Some(rows) = store.antigravity_all_summaries(&db_path) else {
        return;
    };
    let target_keys: Option<HashSet<String>> = cwd
        .filter(|s| !s.trim().is_empty())
        .map(|c| equivalent_project_keys(c).into_iter().collect());

    let mut matched = 0usize;
    for row in rows {
        if row.is_subagent || store.is_session_deleted("agy", &row.conversation_id) {
            continue;
        }
        if let Some(ex) = exclusion
            && ex.matches_antigravity_row(&row)
        {
            continue;
        }
        let matched_ws = if let Some(ref keys) = target_keys {
            row.workspace_paths.iter().find(|ws| {
                equivalent_project_keys(ws)
                    .iter()
                    .any(|k| keys.contains(k))
            })
        } else {
            row.workspace_paths.first()
        };
        let Some(ws) = matched_ws else {
            continue;
        };
        let logs_dir = base
            .join("brain")
            .join(&row.conversation_id)
            .join(".system_generated/logs");
        let transcript = crate::transcript_paths::preferred_agy_transcript_path(&logs_dir);
        let transcript_str = transcript.to_string_lossy().into_owned();
        if let Some(ex) = exclusion
            && ex.is_managed_bot_path(&transcript_str)
        {
            continue;
        }
        let mtime = file_mtime_secs_f64(&transcript)
            .or(row.last_modified_secs)
            .unwrap_or(0.0);
        if let Some(after) = after_epoch_secs
            && mtime < after
        {
            continue;
        }
        let title = row
            .resolved_title
            .as_deref()
            .and_then(clean_summary_title)
            .unwrap_or_else(|| short_session_fallback(&row.conversation_id));
        if exclusion.is_some() && is_bot_coordinator_prompt_text(&title) {
            continue;
        }
        out.push(CatalogSessionRecord {
            provider: "agy".to_string(),
            session_id: row.conversation_id,
            title,
            title_is_summary: row.title_is_summary,
            transcript_path: transcript_str,
            workspace_path: ws.clone(),
            last_modified_secs: mtime,
        });
        matched += 1;
        if let Some(lim) = limit
            && matched >= lim
        {
            break;
        }
    }
}

fn scan_cursor_catalog(
    home_dir: &Path,
    cwd: Option<&str>,
    limit: Option<usize>,
    after_epoch_secs: Option<f64>,
    store: &AgentSessionStore,
    exclusion: Option<&BotExecutionExclusionMatcher>,
    out: &mut Vec<CatalogSessionRecord>,
) {
    let projects_root = home_dir.join(".cursor/projects");
    if !projects_root.is_dir() {
        return;
    }

    let mut seen_ids: HashSet<String> = HashSet::new();
    let mut candidates: Vec<(f64, String, PathBuf, String)> = Vec::new();

    let mut collect_from_transcripts_dir = |transcripts_dir: &Path, ws: &str| {
        let Ok(entries) = std::fs::read_dir(transcripts_dir) else {
            return;
        };
        for entry in entries.flatten() {
            let p = entry.path();
            let Some(name) = p.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if name.starts_with('.') {
                continue;
            }
            let (sid, transcript) = if p.is_dir() {
                (name.to_string(), p.join(format!("{name}.jsonl")))
            } else if name.ends_with(".jsonl") {
                (name.trim_end_matches(".jsonl").to_string(), p)
            } else {
                continue;
            };
            if sid.is_empty()
                || store.is_session_deleted("cursor", &sid)
                || !seen_ids.insert(sid.clone())
            {
                continue;
            }
            let Some(mtime) = file_mtime_secs_f64(&transcript) else {
                continue;
            };
            if let Some(after) = after_epoch_secs
                && mtime < after
            {
                continue;
            }
            candidates.push((mtime, sid, transcript, ws.to_string()));
        }
    };

    if let Some(target_cwd) = cwd.filter(|s| !s.trim().is_empty()) {
        for eq_path in equivalent_project_paths(target_cwd) {
            let transcripts_dir = projects_root
                .join(app_project_dir_encoded(&eq_path))
                .join("agent-transcripts");
            collect_from_transcripts_dir(&transcripts_dir, &eq_path);
        }
    } else if let Ok(project_dirs) = std::fs::read_dir(&projects_root) {
        for proj_entry in project_dirs.flatten() {
            let proj_dir = proj_entry.path();
            if !proj_dir.is_dir() {
                continue;
            }
            let Some(ws) = read_cursor_workspace_path(&proj_dir) else {
                continue;
            };
            collect_from_transcripts_dir(&proj_dir.join("agent-transcripts"), &ws);
        }
    }

    candidates.sort_by(|a, b| b.0.total_cmp(&a.0));

    let mut matched = 0usize;
    for (mtime, sid, path, workspace_path) in candidates {
        let path_str = path.to_string_lossy().into_owned();
        if let Some(ex) = exclusion
            && ex.matches_id_or_paths(&sid, &workspace_path, &path_str)
        {
            continue;
        }
        let title = extract_transcript_title("cursor", &path)
            .unwrap_or_else(|| short_session_fallback(&sid));
        if exclusion.is_some() && is_bot_coordinator_prompt_text(&title) {
            continue;
        }
        out.push(CatalogSessionRecord {
            provider: "cursor".to_string(),
            session_id: sid,
            title,
            title_is_summary: false,
            transcript_path: path_str,
            workspace_path,
            last_modified_secs: mtime,
        });
        matched += 1;
        if let Some(lim) = limit
            && matched >= lim
        {
            break;
        }
    }
}

fn scan_gemini_catalog(
    home_dir: &Path,
    cwd: Option<&str>,
    limit: Option<usize>,
    after_epoch_secs: Option<f64>,
    store: &AgentSessionStore,
    exclusion: Option<&BotExecutionExclusionMatcher>,
    out: &mut Vec<CatalogSessionRecord>,
) {
    let tmp_root = home_dir.join(".gemini/tmp");
    if !tmp_root.is_dir() {
        return;
    }

    let mut seen_ids: HashSet<String> = HashSet::new();
    let mut candidates: Vec<(f64, String, PathBuf, String)> = Vec::new();
    let target_keys: Option<HashSet<String>> = cwd
        .filter(|s| !s.trim().is_empty())
        .map(|c| equivalent_project_keys(c).into_iter().collect());

    let mut matched_dirs: Vec<(PathBuf, String)> = Vec::new();

    if let Some(target_cwd) = cwd.filter(|s| !s.trim().is_empty()) {
        // Check ~/.gemini/projects.json first for direct O(1) mapping.
        let projects_json = home_dir.join(".gemini/projects.json");
        if let Ok(raw) = std::fs::read_to_string(&projects_json)
            && let Ok(val) = serde_json::from_str::<Value>(&raw)
            && let Some(map) = val.get("projects").and_then(Value::as_object)
        {
            for (proj_path, slug_val) in map {
                let Some(slug) = slug_val.as_str().filter(|s| !s.is_empty()) else {
                    continue;
                };
                if let Some(ref keys) = target_keys
                    && equivalent_project_keys(proj_path)
                        .iter()
                        .any(|k| keys.contains(k))
                {
                    let dir = tmp_root.join(slug);
                    if dir.is_dir() {
                        matched_dirs.push((dir, target_cwd.to_string()));
                    }
                }
            }
        }
    }

    if matched_dirs.is_empty()
        && let Ok(project_dirs) = std::fs::read_dir(&tmp_root)
    {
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
            if let Some(ref keys) = target_keys
                && !equivalent_project_keys(raw_cwd)
                    .iter()
                    .any(|k| keys.contains(k))
            {
                continue;
            }
            matched_dirs.push((proj_dir, raw_cwd.to_string()));
        }
    }

    for (proj_dir, ws) in matched_dirs {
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
            let sid = file_name
                .trim_start_matches("session-")
                .trim_end_matches(".json")
                .to_string();
            if sid.is_empty()
                || store.is_session_deleted("gemini", &sid)
                || !seen_ids.insert(sid.clone())
            {
                continue;
            }
            let Some(mtime) = file_mtime_secs_f64(&path) else {
                continue;
            };
            if let Some(after) = after_epoch_secs
                && mtime < after
            {
                continue;
            }
            candidates.push((mtime, sid, path, ws.clone()));
        }
    }

    candidates.sort_by(|a, b| b.0.total_cmp(&a.0));

    let mut matched = 0usize;
    for (mtime, sid, path, workspace_path) in candidates {
        let path_str = path.to_string_lossy().into_owned();
        if let Some(ex) = exclusion
            && ex.matches_id_or_paths(&sid, &workspace_path, &path_str)
        {
            continue;
        }
        let title = extract_transcript_title("gemini", &path)
            .unwrap_or_else(|| short_session_fallback(&sid));
        if exclusion.is_some() && is_bot_coordinator_prompt_text(&title) {
            continue;
        }
        out.push(CatalogSessionRecord {
            provider: "gemini".to_string(),
            session_id: sid,
            title,
            title_is_summary: false,
            transcript_path: path_str,
            workspace_path,
            last_modified_secs: mtime,
        });
        matched += 1;
        if let Some(lim) = limit
            && matched >= lim
        {
            break;
        }
    }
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
            is_bot_coordinator: false,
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

    #[test]
    fn provider_watch_roots_and_remote_scan_script_cover_core_providers() {
        let roots = provider_watch_roots(Path::new("/tmp/fake-home"));
        let sources: HashSet<&str> = roots.iter().map(|r| r.source.as_str()).collect();
        for required in ["claude", "codex", "traecli", "gemini", "agy", "cursor", "opencode"] {
            assert!(
                sources.contains(required),
                "missing watch root for {required}"
            );
        }
        assert!(REMOTE_SSH_SESSION_SCAN_SCRIPT.contains("transcript_full.jsonl"));
        assert!(REMOTE_SSH_SESSION_SCAN_SCRIPT.contains("conversation_summaries.db"));
    }

    #[test]
    fn codex_parser_emits_turn_timings_and_canonical_image_attachments() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-codex-timings-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        ));
        std::fs::create_dir_all(&tmp).unwrap();
        let file_path = tmp.join("rollout.jsonl");
        let lines = [
            r#"{"type":"session_meta","payload":{"id":"codex-1","cwd":"/tmp/demo","model":"gpt-5.4"}}"#,
            r#"{"type":"turn_context","payload":{"turn_id":"turn-1","cwd":"/tmp/demo"}}"#,
            r#"{"type":"event_msg","timestamp":"2027-01-01T00:00:00Z","payload":{"type":"task_started","turn_id":"turn-1"}}"#,
            r#"{"type":"response_item","timestamp":"2027-01-01T00:00:01Z","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<image name=[Image #1] path=\"shots/ui.png\">"},{"type":"input_image","image_url":"data:image/png;base64,AAAA"},{"type":"input_text","text":"</image>"},{"type":"input_text","text":"Review this screen"}]}}"#,
            r#"{"type":"event_msg","timestamp":"2027-01-01T00:00:06Z","payload":{"type":"task_complete","turn_id":"turn-1","duration_ms":5400}}"#,
        ];
        std::fs::write(&file_path, lines.join("\n") + "\n").unwrap();

        let doc = crate::drivers::codex::CodexTranscriptParser::parse_codex_transcript(
            "codex",
            &file_path,
        )
        .expect("parsed codex doc");
        assert_eq!(doc.messages.len(), 1);
        assert_eq!(doc.messages[0].attachments.len(), 1);
        assert_eq!(
            doc.messages[0].attachments[0].path.as_deref(),
            Some("/tmp/demo/shots/ui.png")
        );
        assert_eq!(doc.turn_timings.len(), 1);
        assert_eq!(doc.turn_timings[0].turn_id, "turn-1");
        assert!((doc.turn_timings[0].duration_secs.unwrap() - 5.4).abs() < 0.01);

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn provider_catalog_and_rollout_scan_exclude_bot_executions_before_limit() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-bot-filter-catalog-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        ));
        let user_repo = tmp.join("Projects/my-bot-app");
        let bot_ws = tmp.join(".adeck/daemon/bot/Assistant/Session1-270101-18_00_00");
        std::fs::create_dir_all(&user_repo).unwrap();
        std::fs::create_dir_all(&bot_ws).unwrap();
        let user_repo_str = user_repo.to_string_lossy().to_string();
        let bot_ws_str = bot_ws.to_string_lossy().to_string();

        // 1. Claude project directory with:
        //    - Bot Coordinator session WITH an ai-title summary
        //    - Bot session tracked by state.db session_id
        //    - Normal user session in repo named "my-bot-app"
        let claude_proj = tmp
            .join(".claude/projects")
            .join(claude_project_dir_encoded(&user_repo_str));
        std::fs::create_dir_all(&claude_proj).unwrap();
        std::fs::write(
            claude_proj.join("claude-user-1.jsonl"),
            format!(
                "{{\"type\":\"user\",\"uuid\":\"u1\",\"cwd\":{},\"message\":{{\"role\":\"user\",\"content\":\"Refactor auth middleware\"}}}}\n",
                serde_json::to_string(&user_repo_str).unwrap()
            ),
        )
        .unwrap();
        std::fs::write(
            claude_proj.join("claude-bot-summarized.jsonl"),
            format!(
                "{{\"type\":\"user\",\"uuid\":\"u2\",\"cwd\":{},\"message\":{{\"role\":\"user\",\"content\":\"You are AdeckDaemon Coordinator for isolated session s1\"}}}}\n{{\"type\":\"ai-title\",\"aiTitle\":\"Daily Health Check\"}}\n",
                serde_json::to_string(&user_repo_str).unwrap()
            ),
        )
        .unwrap();
        std::fs::write(
            claude_proj.join("claude-bot-tracked.jsonl"),
            format!(
                "{{\"type\":\"user\",\"uuid\":\"u3\",\"cwd\":{},\"message\":{{\"role\":\"user\",\"content\":\"Check open PRs\"}}}}\n",
                serde_json::to_string(&user_repo_str).unwrap()
            ),
        )
        .unwrap();

        // 2. Antigravity conversation_summaries.db with:
        //    - Bot Coordinator with untitled preview
        //    - Bot Coordinator that later received a summary title
        //    - Bot managed workspace row
        //    - Normal user session in my-bot-app
        let agy_root = tmp.join(".gemini/antigravity-cli");
        std::fs::create_dir_all(&agy_root).unwrap();
        let agy_db = agy_root.join("conversation_summaries.db");
        {
            let conn = rusqlite::Connection::open(&agy_db).unwrap();
            let user_uri = format!("[\"file://{user_repo_str}\"]");
            let bot_uri = format!("[\"file://{bot_ws_str}\"]");
            conn.execute_batch(
                "CREATE TABLE conversation_summaries (
                    conversation_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL DEFAULT '',
                    preview TEXT NOT NULL DEFAULT '',
                    last_modified_time TEXT NOT NULL DEFAULT '',
                    workspace_uris TEXT NOT NULL DEFAULT '[]',
                    status TEXT NOT NULL DEFAULT '',
                    agent_name TEXT NOT NULL DEFAULT '',
                    parent_conversation_id TEXT NOT NULL DEFAULT '',
                    nesting_depth INTEGER NOT NULL DEFAULT 0,
                    not_fully_idle INTEGER NOT NULL DEFAULT 0,
                    killed INTEGER NOT NULL DEFAULT 0
                );",
            )
            .unwrap();
            for (id, title, preview, ts, uri) in [
                (
                    "agy-bot-preview",
                    "",
                    "You are AdeckDaemon Coordinator for isolated session s1",
                    "2027-01-02 10:03:00+00:00",
                    user_uri.as_str(),
                ),
                (
                    "agy-bot-summarized",
                    "Summarize release status",
                    "You are AdeckDaemon Coordinator for isolated session s2",
                    "2027-01-02 10:02:00+00:00",
                    user_uri.as_str(),
                ),
                (
                    "agy-bot-ws",
                    "Normal-looking title",
                    "Hello",
                    "2027-01-02 10:01:00+00:00",
                    bot_uri.as_str(),
                ),
                (
                    "agy-user-1",
                    "Fix sidebar shimmer",
                    "Align sidebar Thinking shimmer",
                    "2027-01-02 10:00:00+00:00",
                    user_uri.as_str(),
                ),
            ] {
                conn.execute(
                    "INSERT INTO conversation_summaries VALUES (?1, ?2, ?3, ?4, ?5, 'CASCADE_RUN_STATUS_IDLE', 'antigravity', '', 0, 0, 0)",
                    rusqlite::params![id, title, preview, ts, uri],
                )
                .unwrap();
            }
        }

        // 3. Codex rollouts with a newer Bot run + an older normal user run, querying limit = 1.
        let rollout_base = tmp.join("codex-sessions");
        std::fs::create_dir_all(&rollout_base).unwrap();
        std::fs::write(
            rollout_base.join("rollout-2027-01-02T10-00-00-11111111-1111-1111-1111-111111111111.jsonl"),
            format!(
                "{{\"type\":\"session_meta\",\"payload\":{{\"cwd\":{}}}}}\n{{\"type\":\"response_item\",\"payload\":{{\"type\":\"message\",\"role\":\"user\",\"content\":[{{\"type\":\"input_text\",\"text\":\"Implement feature\"}}]}}}}\n",
                serde_json::to_string(&user_repo_str).unwrap()
            ),
        )
        .unwrap();
        std::fs::write(
            rollout_base.join("rollout-2027-01-02T10-05-00-22222222-2222-2222-2222-222222222222.jsonl"),
            format!(
                "{{\"type\":\"session_meta\",\"payload\":{{\"cwd\":{}}}}}\n{{\"type\":\"response_item\",\"payload\":{{\"type\":\"message\",\"role\":\"user\",\"content\":[{{\"type\":\"input_text\",\"text\":\"You are AdeckDaemon Coordinator for isolated session s3\"}}]}}}}\n",
                serde_json::to_string(&user_repo_str).unwrap()
            ),
        )
        .unwrap();

        let mut tracked_ids = HashSet::new();
        tracked_ids.insert("claude-bot-tracked".to_string());
        let matcher = BotExecutionExclusionMatcher::new(tracked_ids, &tmp.join(".adeck/daemon"), &tmp);
        let store = AgentSessionStore::new();

        // Claude limit = 1 must still return the single interactive user session even though
        // two Bot sessions sit alongside it.
        let claude_rows = scan_provider_sessions_filtered(
            &tmp,
            Some("claude"),
            Some(&user_repo_str),
            Some(1),
            None,
            &store,
            Some(&matcher),
        );
        assert_eq!(
            claude_rows.iter().map(|r| r.session_id.as_str()).collect::<Vec<_>>(),
            vec!["claude-user-1"]
        );

        // Antigravity limit = 1 must skip both newer Bot rows (preview & summarized) and return agy-user-1.
        let agy_rows = scan_provider_sessions_filtered(
            &tmp,
            Some("agy"),
            Some(&user_repo_str),
            Some(1),
            None,
            &store,
            Some(&matcher),
        );
        assert_eq!(
            agy_rows.iter().map(|r| r.session_id.as_str()).collect::<Vec<_>>(),
            vec!["agy-user-1"]
        );

        // Managed bot workspace itself returns empty.
        assert!(
            scan_provider_sessions_filtered(
                &tmp,
                None,
                Some(&bot_ws_str),
                Some(20),
                None,
                &store,
                Some(&matcher),
            )
            .is_empty()
        );

        // Rollout scan with limit = 1 excludes the Bot Coordinator rollout and returns the user rollout.
        let codex_rows = scan_rollout_sessions_filtered(
            "codex",
            Some(std::slice::from_ref(&rollout_base)),
            Some(&user_repo_str),
            Some(1),
            None,
            &store,
            Some(&matcher),
        );
        assert_eq!(
            codex_rows.iter().map(|r| r.session_id.as_str()).collect::<Vec<_>>(),
            vec!["11111111-1111-1111-1111-111111111111"]
        );

        // rank_project_directories skips Bot managed directories and Coordinator sessions.
        let ranked = rank_project_directories(
            &[
                mk_session("claude", "u1", &user_repo_str, 100),
                DiscoveredCliSession {
                    is_bot_coordinator: true,
                    ..mk_session("agy", "b1", &user_repo_str, 200)
                },
                mk_session("claude", "b2", &bot_ws_str, 300),
            ],
            &[],
            10,
        );
        assert_eq!(ranked.len(), 1);
        assert_eq!(ranked[0].path, user_repo_str);
        assert_eq!(ranked[0].session_count, 1);

        // Remote SSH scan script enforces the same Bot exclusion rules.
        assert!(REMOTE_SSH_SESSION_SCAN_SCRIPT.contains("is_bot_managed_path"));
        assert!(REMOTE_SSH_SESSION_SCAN_SCRIPT.contains("is_bot_coordinator_text"));

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
