//! Unified read-only Agent session metadata, title, summary, lineage, and step
//! store shared across all Adeck surfaces (left tab rail, right session sidebar,
//! HUD, and remote clients).
//!
//! All provider SQLite databases and index files (`conversation_summaries.db`,
//! TraeCLI `state_5.sqlite`, Codex `session_index.jsonl`, Claude transcript
//! titles, and Antigravity conversation `steps` tables) are read here behind a
//! bounded, file-fingerprint-invalidated cache so no surface duplicates readers
//! or diverges in title/lifecycle semantics.

use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::UNIX_EPOCH;

use chrono::DateTime;
use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use serde_json::Value;

const MAX_CACHED_STORES: usize = 16;
const CLAUDE_TITLE_WINDOW_BYTES: u64 = 65_536;

/// Canonical resolved session title with provider-specific provenance.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResolvedSessionTitle {
    pub title: String,
    /// Matches `SessionTitleSource` raw values in `AdeckCore`:
    /// `codexThreadName`, `traeCliThreadName`, `traeCliFirstPrompt`,
    /// `claudeCustomTitle`, `claudeAiTitle`, `antigravityTitle`,
    /// `antigravityPreview`.
    pub source: String,
    /// True when the title is an agent-generated summary or explicit user
    /// rename; false when it is a first-prompt / preview fallback.
    pub is_summary: bool,
}

/// Canonical row materialized from Antigravity's `conversation_summaries.db`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AntigravitySummaryRow {
    pub conversation_id: String,
    pub title: Option<String>,
    pub preview: Option<String>,
    /// Cleaned `title` when available, otherwise cleaned `preview`.
    pub resolved_title: Option<String>,
    /// `"antigravityTitle"` when `title` was used, `"antigravityPreview"` when
    /// `preview` was used, or `None` when both are empty.
    pub title_source: Option<String>,
    pub title_is_summary: bool,
    pub status: Option<String>,
    pub not_fully_idle: Option<bool>,
    #[serde(default)]
    pub has_waiting_steps: bool,
    pub killed: bool,
    pub is_fully_idle: bool,
    pub agent_name: String,
    pub parent_conversation_id: String,
    pub nesting_depth: i64,
    pub is_subagent: bool,
    pub direct_child_count: usize,
    pub workspace_paths: Vec<String>,
    pub last_modified_secs: Option<f64>,
}

/// Read-only snapshot of an Antigravity conversation `steps` table, including
/// canonical state classification computed by `adeck-agent-core`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AntigravityStepsSnapshot {
    pub statuses: HashMap<i64, i64>,
    pub last_step_index: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_step_type: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_step_status: Option<i64>,
    /// Canonical reconciled state: `"waiting_for_user"`, `"turn_cut"`,
    /// `"running"`, or `"unknown"`.
    #[serde(default = "default_antigravity_reconciled_state")]
    pub reconciled_state: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waiting_step: Option<i64>,
}

fn default_antigravity_reconciled_state() -> String {
    "unknown".to_string()
}

/// Subagent spawn metadata read from Codex's `state_5.sqlite`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CodexSubagentDbMeta {
    pub parent_thread_id: String,
    pub agent_role: Option<String>,
    pub agent_nickname: Option<String>,
}

/// Session catalog row read from OpenCode's `opencode.db`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OpenCodeSessionRow {
    pub id: String,
    pub title: String,
    pub directory: String,
    pub time_updated_ms: i64,
    #[serde(default)]
    pub transcript_path: String,
}

/// Recent text message preview from an OpenCode session.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OpenCodeRecentMessage {
    pub is_user: bool,
    pub text: String,
}

/// Result of resolving an active OpenCode CLI process against `opencode.db`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct OpenCodeActiveSessionLookup {
    pub session_id: String,
    pub transcript_path: String,
    pub modified_at_secs: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default)]
    pub recent_messages: Vec<OpenCodeRecentMessage>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct StoreFileFingerprint {
    mtime_ns: u128,
    size: u64,
    wal_mtime_ns: u128,
    wal_size: u64,
}

impl StoreFileFingerprint {
    fn for_path(path: &Path) -> Option<Self> {
        let meta = std::fs::metadata(path).ok()?;
        let mtime_ns = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let size = meta.len();

        let wal_path = PathBuf::from(format!("{}-wal", path.display()));
        let (wal_mtime_ns, wal_size) = match std::fs::metadata(&wal_path) {
            Ok(wm) => (
                wm.modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_nanos())
                    .unwrap_or(0),
                wm.len(),
            ),
            Err(_) => (0, 0),
        };

        Some(Self {
            mtime_ns,
            size,
            wal_mtime_ns,
            wal_size,
        })
    }
}

struct CachedAntigravityDb {
    fingerprint: StoreFileFingerprint,
    rows: Vec<AntigravitySummaryRow>,
    index_by_id: HashMap<String, usize>,
}

struct CachedCodexIndex {
    fingerprint: StoreFileFingerprint,
    names: HashMap<String, String>,
}

struct CachedStateTitles {
    fingerprint: StoreFileFingerprint,
    is_traecli: bool,
    titles: HashMap<String, ResolvedSessionTitle>,
}

struct BoundedMap<V> {
    order: VecDeque<PathBuf>,
    entries: HashMap<PathBuf, V>,
    max_entries: usize,
}

impl<V> BoundedMap<V> {
    fn new(max_entries: usize) -> Self {
        Self {
            order: VecDeque::with_capacity(max_entries),
            entries: HashMap::with_capacity(max_entries),
            max_entries,
        }
    }

    fn get(&self, key: &Path) -> Option<&V> {
        self.entries.get(key)
    }

    fn insert(&mut self, key: PathBuf, value: V) {
        if self.entries.contains_key(&key) {
            self.entries.insert(key, value);
            return;
        }
        while self.entries.len() >= self.max_entries {
            if let Some(oldest) = self.order.pop_front() {
                self.entries.remove(&oldest);
            } else {
                break;
            }
        }
        self.order.push_back(key.clone());
        self.entries.insert(key, value);
    }
}

/// Thread-safe, bounded-memory unified store for reading CLI Agent session
/// metadata, titles, summaries, lineage, and step states.
pub struct AgentSessionStore {
    antigravity_cache: Mutex<BoundedMap<CachedAntigravityDb>>,
    codex_index_cache: Mutex<BoundedMap<CachedCodexIndex>>,
    state_titles_cache: Mutex<BoundedMap<CachedStateTitles>>,
    deleted_sessions: Mutex<HashSet<(String, String)>>,
}

impl Default for AgentSessionStore {
    fn default() -> Self {
        Self::new()
    }
}

impl AgentSessionStore {
    pub fn new() -> Self {
        Self {
            antigravity_cache: Mutex::new(BoundedMap::new(MAX_CACHED_STORES)),
            codex_index_cache: Mutex::new(BoundedMap::new(MAX_CACHED_STORES)),
            state_titles_cache: Mutex::new(BoundedMap::new(MAX_CACHED_STORES)),
            deleted_sessions: Mutex::new(HashSet::new()),
        }
    }

    /// Record explicitly deleted `(provider, session_id)` tombstones and clear
    /// cached external store snapshots so deleted sessions cannot resurrect.
    pub fn mark_sessions_deleted(&self, items: &[(String, String)]) {
        if items.is_empty() {
            return;
        }
        if let Ok(mut deleted) = self.deleted_sessions.lock() {
            for (provider, session_id) in items {
                let normalized = normalize_provider(provider);
                let trimmed = session_id.trim();
                if !normalized.is_empty() && !trimmed.is_empty() {
                    deleted.insert((normalized.to_string(), trimmed.to_string()));
                }
            }
        }
        self.invalidate_all_caches();
    }

    /// Returns true if `(provider, session_id)` was explicitly deleted.
    pub fn is_session_deleted(&self, provider: &str, session_id: &str) -> bool {
        let normalized = normalize_provider(provider);
        let trimmed = session_id.trim();
        if normalized.is_empty() || trimmed.is_empty() {
            return false;
        }
        self.deleted_sessions
            .lock()
            .map(|guard| guard.contains(&(normalized.to_string(), trimmed.to_string())))
            .unwrap_or(false)
    }

    /// Drops cached SQLite/JSONL snapshots so the next read observes fresh disk state.
    pub fn invalidate_all_caches(&self) {
        if let Ok(mut guard) = self.antigravity_cache.lock() {
            guard.order.clear();
            guard.entries.clear();
        }
        if let Ok(mut guard) = self.codex_index_cache.lock() {
            guard.order.clear();
            guard.entries.clear();
        }
        if let Ok(mut guard) = self.state_titles_cache.lock() {
            guard.order.clear();
            guard.entries.clear();
        }
    }

    /// Resolve a canonical session title for any supported CLI provider.
    pub fn resolve_title(
        &self,
        provider: &str,
        session_id: &str,
        cwd: Option<&str>,
        transcript_path: Option<&str>,
        database_path: Option<&str>,
    ) -> Option<ResolvedSessionTitle> {
        let trimmed_id = session_id.trim();
        if trimmed_id.is_empty() {
            return None;
        }

        match normalize_provider(provider) {
            "codex" => {
                if let Some(explicit) = database_path.filter(|p| !p.trim().is_empty()) {
                    let path = Path::new(explicit);
                    if explicit.ends_with(".sqlite") || explicit.ends_with(".db") {
                        return state_db_single_title(trimmed_id, path, false);
                    }
                    let names = self.codex_thread_names(Some(path));
                    let title = names.get(trimmed_id)?;
                    return Some(ResolvedSessionTitle {
                        title: title.clone(),
                        source: "codexThreadName".to_string(),
                        is_summary: true,
                    });
                }
                let index_path = default_codex_index_path();
                if let Some(title) = self
                    .codex_thread_names(Some(&index_path))
                    .get(trimmed_id)
                    .filter(|t| !crate::transcript_signals::is_codex_injected_context(t))
                {
                    return Some(ResolvedSessionTitle {
                        title: title.clone(),
                        source: "codexThreadName".to_string(),
                        is_summary: true,
                    });
                }
                let state_path = default_codex_state_path();
                state_db_single_title(trimmed_id, &state_path, false)
            }
            "claude" => {
                if let Some(path) = transcript_path.filter(|p| !p.trim().is_empty()) {
                    return claude_title_from_transcript(Path::new(path));
                }
                let cwd = cwd.filter(|c| !c.trim().is_empty())?;
                let path = claude_transcript_path(trimmed_id, cwd)?;
                claude_title_from_transcript(&path)
            }
            "traecli" => {
                if let Some(explicit) = database_path.filter(|p| !p.trim().is_empty()) {
                    let path = Path::new(explicit);
                    if explicit.ends_with(".jsonl") {
                        let names = self.codex_thread_names(Some(path));
                        let title = names.get(trimmed_id)?;
                        return Some(ResolvedSessionTitle {
                            title: title.clone(),
                            source: "traeCliThreadName".to_string(),
                            is_summary: true,
                        });
                    }
                    return state_db_single_title(trimmed_id, path, true);
                }
                let index_path = default_traecli_index_path();
                if let Some(title) = self
                    .codex_thread_names(Some(&index_path))
                    .get(trimmed_id)
                    .filter(|t| !crate::transcript_signals::is_codex_injected_context(t))
                {
                    return Some(ResolvedSessionTitle {
                        title: title.clone(),
                        source: "traeCliThreadName".to_string(),
                        is_summary: true,
                    });
                }
                let db_path = default_traecli_state_path();
                state_db_single_title(trimmed_id, &db_path, true)
            }
            "agy" => {
                let db_path = database_path
                    .filter(|p| !p.trim().is_empty())
                    .map(PathBuf::from)
                    .unwrap_or_else(|| antigravity_summaries_db_path(transcript_path, None));
                let row = self
                    .antigravity_summaries(&[trimmed_id.to_string()], &db_path)
                    .remove(trimmed_id)?;
                let title = row.resolved_title?;
                let source = row
                    .title_source
                    .unwrap_or_else(|| "antigravityTitle".to_string());
                Some(ResolvedSessionTitle {
                    title,
                    source,
                    is_summary: row.title_is_summary,
                })
            }
            _ => None,
        }
    }

    /// Batch-read Antigravity summaries (`title`, `preview`, `resolved_title`,
    /// lifecycle state, and parent/child lineage) from the cached store.
    pub fn antigravity_summaries(
        &self,
        session_ids: &[String],
        database_path: &Path,
    ) -> HashMap<String, AntigravitySummaryRow> {
        if session_ids.is_empty() {
            return HashMap::new();
        }
        let Some(rows_and_index) = self.load_antigravity_snapshot(database_path) else {
            return HashMap::new();
        };
        let mut out = HashMap::with_capacity(session_ids.len());
        for id in session_ids {
            if id.is_empty() || self.is_session_deleted("agy", id) {
                continue;
            }
            if let Some(&idx) = rows_and_index.1.get(id)
                && let Some(row) = rows_and_index.0.get(idx)
            {
                out.insert(id.clone(), row.clone());
            }
        }
        out
    }

    /// Read all Antigravity summary rows from `database_path` using the
    /// fingerprint-invalidated cache.
    ///
    /// Returns `Some(vec![])` when the database file does not exist, `None`
    /// when the file exists but could not be opened/queried, and `Some(rows)`
    /// on success.
    pub fn antigravity_all_summaries(
        &self,
        database_path: &Path,
    ) -> Option<Vec<AntigravitySummaryRow>> {
        if !database_path.exists() {
            return Some(Vec::new());
        }
        self.load_antigravity_snapshot(database_path).map(|(rows, _)| {
            rows.into_iter()
                .filter(|row| !self.is_session_deleted("agy", &row.conversation_id))
                .collect()
        })
    }

    /// Read specific step statuses plus `MAX(idx)` from an Antigravity
    /// conversation database (`conversations/<id>.db`).
    pub fn antigravity_steps(
        &self,
        database_path: &Path,
        steps: &[i64],
    ) -> Option<AntigravityStepsSnapshot> {
        read_antigravity_steps(database_path, steps)
    }

    /// Look up a Codex session's `rollout_path` from `~/.codex/state_5.sqlite`.
    pub fn codex_rollout_path(
        &self,
        session_id: &str,
        state_path: Option<&Path>,
    ) -> Option<String> {
        let path = state_path
            .map(PathBuf::from)
            .unwrap_or_else(default_codex_state_path);
        let conn = open_sqlite_readonly(&path)?;
        let mut stmt = conn
            .prepare("SELECT rollout_path FROM threads WHERE id = ?1 LIMIT 1;")
            .ok()?;
        let mut rows = stmt.query([session_id]).ok()?;
        let row = rows.next().ok()??;
        col_non_empty_string(row, 0)
    }

    /// Look up Codex subagent parent/role/nickname metadata from `state_5.sqlite`.
    pub fn codex_subagent_metadata(
        &self,
        thread_id: &str,
        state_path: Option<&Path>,
    ) -> Option<CodexSubagentDbMeta> {
        let path = state_path
            .map(PathBuf::from)
            .unwrap_or_else(default_codex_state_path);
        let conn = open_sqlite_readonly(&path)?;
        let sql = "SELECT e.parent_thread_id, t.agent_role, t.agent_nickname, t.source \
                   FROM thread_spawn_edges e \
                   LEFT JOIN threads t ON t.id = e.child_thread_id \
                   WHERE e.child_thread_id = ?1 \
                   LIMIT 1;";
        let mut stmt = conn.prepare(sql).ok()?;
        let mut rows = stmt.query([thread_id]).ok()?;
        let row = rows.next().ok()??;
        let parent_thread_id = col_non_empty_string(row, 0)?;
        let mut agent_role = col_non_empty_string(row, 1);
        let mut agent_nickname = col_non_empty_string(row, 2);
        if let Some(source) = col_non_empty_string(row, 3)
            && let Ok(val) = serde_json::from_str::<Value>(&source)
        {
            if agent_role.is_none() {
                agent_role = first_string_recursively(&val, "agent_role");
            }
            if agent_nickname.is_none() {
                agent_nickname = first_string_recursively(&val, "agent_nickname");
            }
        }
        Some(CodexSubagentDbMeta {
            parent_thread_id,
            agent_role,
            agent_nickname,
        })
    }

    /// Look up a Codex child thread's spawn edge status in `state_5.sqlite`.
    pub fn codex_thread_spawn_status(
        &self,
        child_thread_id: &str,
        state_path: Option<&Path>,
    ) -> Option<String> {
        let path = state_path
            .map(PathBuf::from)
            .unwrap_or_else(default_codex_state_path);
        let conn = open_sqlite_readonly(&path)?;
        let mut stmt = conn
            .prepare("SELECT status FROM thread_spawn_edges WHERE child_thread_id = ?1 LIMIT 1;")
            .ok()?;
        let mut rows = stmt.query([child_thread_id]).ok()?;
        let row = rows.next().ok()??;
        col_non_empty_string(row, 0)
    }

    /// List OpenCode sessions from `opencode.db`, optionally filtered by
    /// normalized lowercase `cwd` and bounded by `limit`.
    pub fn opencode_sessions(
        &self,
        database_path: Option<&Path>,
        cwd_normalized: Option<&str>,
        limit: Option<usize>,
    ) -> Option<Vec<OpenCodeSessionRow>> {
        let path = database_path
            .map(PathBuf::from)
            .unwrap_or_else(default_opencode_db_path);
        if !path.exists() {
            return Some(Vec::new());
        }
        let conn = open_sqlite_readonly(&path)?;
        let mut results = Vec::new();
        let db_path_str = path.to_string_lossy().into_owned();
        if let Some(cwd) = cwd_normalized.filter(|s| !s.is_empty()) {
            let lim = limit.unwrap_or(100) as i64;
            let equivalent_keys = crate::project_catalog::equivalent_project_keys(cwd);
            let mut key_set: std::collections::HashSet<String> =
                equivalent_keys.into_iter().collect();
            let raw_lower = cwd.trim_end_matches('/').to_lowercase();
            if !raw_lower.is_empty() {
                key_set.insert(raw_lower);
            }
            let mut stmt = conn
                .prepare(
                    "SELECT id, title, time_updated, directory \
                     FROM session \
                     WHERE time_archived IS NULL \
                     ORDER BY time_updated DESC;",
                )
                .ok()?;
            let mut rows = stmt.query([]).ok()?;
            let mut canon_cache: HashMap<String, String> = HashMap::new();
            while let Ok(Some(row)) = rows.next() {
                if results.len() as i64 >= lim {
                    break;
                }
                let Some(id) = col_non_empty_string(row, 0) else {
                    continue;
                };
                if self.is_session_deleted("opencode", &id) {
                    continue;
                }
                let directory = col_string(row, 3).unwrap_or_default();
                let dir_key = crate::project_catalog::normalize_project_key(&directory);
                let matched = key_set.contains(&dir_key) || {
                    let canon_key = canon_cache.entry(dir_key).or_insert_with(|| {
                        let (canon, _) =
                            crate::project_catalog::canonicalize_project_path(&directory);
                        crate::project_catalog::normalize_project_key(&canon)
                    });
                    key_set.contains(canon_key.as_str())
                };
                if !matched {
                    continue;
                }
                let title = col_string(row, 1)
                    .map(|s| s.trim().to_string())
                    .unwrap_or_default();
                let time_updated_ms = row.get::<_, i64>(2).unwrap_or(0);
                let transcript_path = format!("{db_path_str}#{id}");
                results.push(OpenCodeSessionRow {
                    id,
                    title,
                    directory,
                    time_updated_ms,
                    transcript_path,
                });
            }
        } else {
            let mut stmt = conn
                .prepare(
                    "SELECT id, title, time_updated, directory \
                     FROM session \
                     WHERE time_archived IS NULL \
                     ORDER BY time_updated DESC;",
                )
                .ok()?;
            let mut rows = stmt.query([]).ok()?;
            while let Ok(Some(row)) = rows.next() {
                let Some(id) = col_non_empty_string(row, 0) else {
                    continue;
                };
                if self.is_session_deleted("opencode", &id) {
                    continue;
                }
                let title = col_string(row, 1)
                    .map(|s| s.trim().to_string())
                    .unwrap_or_default();
                let time_updated_ms = row.get::<_, i64>(2).unwrap_or(0);
                let Some(directory) = col_non_empty_string(row, 3) else {
                    continue;
                };
                let transcript_path = format!("{db_path_str}#{id}");
                results.push(OpenCodeSessionRow {
                    id,
                    title,
                    directory,
                    time_updated_ms,
                    transcript_path,
                });
            }
        }
        Some(results)
    }

    /// O(1) existence check for whether an OpenCode session has any recorded parts.
    pub fn opencode_has_any_part(
        &self,
        database_path: Option<&Path>,
        session_id: &str,
    ) -> Option<bool> {
        let path = database_path
            .map(PathBuf::from)
            .unwrap_or_else(default_opencode_db_path);
        if !path.exists() {
            return Some(false);
        }
        let conn = open_sqlite_readonly(&path)?;
        let mut stmt = conn
            .prepare("SELECT 1 FROM part WHERE session_id = ?1 LIMIT 1;")
            .ok()?;
        let mut rows = stmt.query([session_id]).ok()?;
        match rows.next() {
            Ok(Some(_)) => Some(true),
            Ok(None) => Some(false),
            Err(_) => None,
        }
    }

    /// Resolves the most recently updated active OpenCode session for `cwd`
    /// updated on or after `after_epoch_ms - 10_000`, together with its latest
    /// model name and recent text conversation turns.
    pub fn opencode_find_active_session(
        &self,
        database_path: Option<&Path>,
        cwd: &str,
        after_epoch_ms: Option<i64>,
        message_limit: usize,
    ) -> Option<OpenCodeActiveSessionLookup> {
        let path = database_path
            .map(PathBuf::from)
            .unwrap_or_else(default_opencode_db_path);
        if !path.exists() {
            return None;
        }
        let conn = open_sqlite_readonly(&path)?;
        let mut stmt = conn
            .prepare(
                "SELECT id, time_updated \
                 FROM session \
                 WHERE time_archived IS NULL \
                   AND ( \
                     directory = ?1 \
                     OR EXISTS ( \
                         SELECT 1 \
                         FROM message m \
                         WHERE m.session_id = session.id \
                           AND json_extract(m.data, '$.path.cwd') = ?2 \
                     ) \
                   ) \
                 ORDER BY time_updated DESC \
                 LIMIT 20;",
            )
            .ok()?;

        let min_updated_ms = after_epoch_ms.map(|ms| ms.saturating_sub(10_000));
        let mut chosen: Option<(String, i64)> = None;
        let mut rows = stmt.query([cwd, cwd]).ok()?;
        while let Ok(Some(row)) = rows.next() {
            let Some(session_id) = col_non_empty_string(row, 0) else {
                continue;
            };
            if self.is_session_deleted("opencode", &session_id) {
                continue;
            }
            let updated_ms = row.get::<_, i64>(1).unwrap_or(0);
            if let Some(min_ms) = min_updated_ms
                && updated_ms < min_ms
            {
                continue;
            }
            chosen = Some((session_id, updated_ms));
            break;
        }
        drop(rows);
        drop(stmt);

        let (session_id, updated_ms) = chosen?;

        let mut model: Option<String> = None;
        if let Ok(mut msg_stmt) = conn.prepare(
            "SELECT data FROM message WHERE session_id = ?1 ORDER BY time_updated DESC LIMIT 12;",
        ) && let Ok(mut msg_rows) = msg_stmt.query([session_id.as_str()])
        {
            while let Ok(Some(row)) = msg_rows.next() {
                if model.is_some() {
                    break;
                }
                if let Some(raw) = col_non_empty_string(row, 0)
                    && let Ok(val) = serde_json::from_str::<Value>(&raw)
                {
                    model = val
                        .get("modelID")
                        .and_then(|v| v.as_str())
                        .or_else(|| {
                            val.get("model")
                                .and_then(|m| m.get("modelID"))
                                .and_then(|v| v.as_str())
                        })
                        .filter(|s| !s.trim().is_empty())
                        .map(ToString::to_string);
                }
            }
        }

        let mut seen_msg_ids: HashSet<String> = HashSet::new();
        let mut combined: Vec<(i64, OpenCodeRecentMessage)> = Vec::new();
        if let Ok(mut part_stmt) = conn.prepare(
            "SELECT p.message_id, json_extract(m.data, '$.role'), p.time_created, p.data \
             FROM part p \
             JOIN message m ON m.id = p.message_id \
             WHERE p.session_id = ?1 \
             ORDER BY p.time_created DESC \
             LIMIT 80;",
        ) && let Ok(mut part_rows) = part_stmt.query([session_id.as_str()])
        {
            while let Ok(Some(row)) = part_rows.next() {
                let Some(message_id) = col_non_empty_string(row, 0) else {
                    continue;
                };
                if seen_msg_ids.contains(&message_id) {
                    continue;
                }
                let Some(role) = col_non_empty_string(row, 1) else {
                    continue;
                };
                if role != "user" && role != "assistant" {
                    continue;
                }
                let Some(raw) = col_non_empty_string(row, 3) else {
                    continue;
                };
                let Ok(val) = serde_json::from_str::<Value>(&raw) else {
                    continue;
                };
                if val.get("type").and_then(|v| v.as_str()) != Some("text") {
                    continue;
                }
                let Some(text) = val
                    .get("text")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                else {
                    continue;
                };
                seen_msg_ids.insert(message_id);
                let created_ms = row.get::<_, i64>(2).unwrap_or(0);
                combined.push((
                    created_ms,
                    OpenCodeRecentMessage {
                        is_user: role == "user",
                        text: text.to_string(),
                    },
                ));
            }
        }
        combined.sort_by_key(|(ts, _)| *ts);
        let limit = message_limit.clamp(1, 200);
        let start = combined.len().saturating_sub(limit);
        let recent_messages = combined.into_iter().skip(start).map(|(_, m)| m).collect();

        let transcript_path = format!("{}#{}", path.display(), session_id);
        Some(OpenCodeActiveSessionLookup {
            session_id,
            transcript_path,
            modified_at_secs: updated_ms as f64 / 1000.0,
            model,
            recent_messages,
        })
    }

    /// Read all Codex thread names from `~/.codex/session_index.jsonl` (or an
    /// explicit override path), cached by file fingerprint.
    pub fn codex_thread_names(&self, index_path: Option<&Path>) -> HashMap<String, String> {
        let path = index_path
            .map(PathBuf::from)
            .unwrap_or_else(default_codex_index_path);
        let Some(fp) = StoreFileFingerprint::for_path(&path) else {
            return HashMap::new();
        };

        if let Ok(guard) = self.codex_index_cache.lock()
            && let Some(cached) = guard.get(&path)
            && cached.fingerprint == fp
        {
            return cached.names.clone();
        }

        let Ok(contents) = std::fs::read_to_string(&path) else {
            return HashMap::new();
        };
        let names = parse_codex_thread_names(&contents);
        if let Ok(mut guard) = self.codex_index_cache.lock() {
            guard.insert(
                path,
                CachedCodexIndex {
                    fingerprint: fp,
                    names: names.clone(),
                },
            );
        }
        names
    }

    /// Read canonical thread titles for Codex or TraeCli by merging
    /// `state_5.sqlite` (`threads.name` > `threads.title` > `threads.first_user_message`)
    /// with `session_index.jsonl` (`thread_name`, highest priority).
    /// Both underlying files are cached by `(path, fingerprint)`.
    pub fn thread_titles(
        &self,
        provider: &str,
        index_path: Option<&Path>,
        state_db_path: Option<&Path>,
    ) -> HashMap<String, ResolvedSessionTitle> {
        let is_traecli = normalize_provider(provider) == "traecli";
        let resolved_db = state_db_path
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                if is_traecli {
                    default_traecli_state_path()
                } else {
                    default_codex_state_path()
                }
            });
        let resolved_index = index_path
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                if is_traecli {
                    default_traecli_index_path()
                } else {
                    default_codex_index_path()
                }
            });

        let mut merged = self.state_db_titles(&resolved_db, is_traecli);
        let summary_source = if is_traecli {
            "traeCliThreadName"
        } else {
            "codexThreadName"
        };
        for (id, name) in self.codex_thread_names(Some(&resolved_index)) {
            if crate::transcript_signals::is_codex_injected_context(&name) {
                continue;
            }
            merged.insert(
                id,
                ResolvedSessionTitle {
                    title: name,
                    source: summary_source.to_string(),
                    is_summary: true,
                },
            );
        }
        merged
    }

    fn state_db_titles(
        &self,
        database_path: &Path,
        is_traecli: bool,
    ) -> HashMap<String, ResolvedSessionTitle> {
        let Some(fp) = StoreFileFingerprint::for_path(database_path) else {
            return HashMap::new();
        };
        if let Ok(guard) = self.state_titles_cache.lock()
            && let Some(cached) = guard.get(database_path)
            && cached.fingerprint == fp
            && cached.is_traecli == is_traecli
        {
            return cached.titles.clone();
        }

        let titles = read_all_state_db_titles(database_path, is_traecli);
        if let Ok(mut guard) = self.state_titles_cache.lock() {
            guard.insert(
                database_path.to_path_buf(),
                CachedStateTitles {
                    fingerprint: fp,
                    is_traecli,
                    titles: titles.clone(),
                },
            );
        }
        titles
    }

    fn load_antigravity_snapshot(
        &self,
        database_path: &Path,
    ) -> Option<(Vec<AntigravitySummaryRow>, HashMap<String, usize>)> {
        let fp = StoreFileFingerprint::for_path(database_path)?;

        if let Ok(guard) = self.antigravity_cache.lock()
            && let Some(cached) = guard.get(database_path)
            && cached.fingerprint == fp
        {
            return Some((cached.rows.clone(), cached.index_by_id.clone()));
        }

        let rows = query_antigravity_summaries_db(database_path)?;
        let mut index_by_id = HashMap::with_capacity(rows.len());
        for (idx, row) in rows.iter().enumerate() {
            index_by_id.insert(row.conversation_id.clone(), idx);
        }

        if let Ok(mut guard) = self.antigravity_cache.lock() {
            guard.insert(
                database_path.to_path_buf(),
                CachedAntigravityDb {
                    fingerprint: fp,
                    rows: rows.clone(),
                    index_by_id: index_by_id.clone(),
                },
            );
        }

        Some((rows, index_by_id))
    }
}

/// Opens a SQLite database strictly for read-only queries while remaining
/// compatible with cleanly-closed WAL databases whose `-shm` sidecar was
/// removed by the last writer.
pub fn open_sqlite_readonly(path: &Path) -> Option<Connection> {
    if !path.exists() {
        return None;
    }

    // Prefer READ_WRITE + PRAGMA query_only = ON so SQLite can recover a
    // cleanly-closed WAL database missing its -shm file without permitting writes.
    if let Ok(conn) = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) {
        let _ = conn.execute_batch("PRAGMA query_only = ON; PRAGMA busy_timeout = 100;");
        return Some(conn);
    }

    if let Ok(conn) = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) {
        let _ = conn.execute_batch("PRAGMA query_only = ON; PRAGMA busy_timeout = 100;");
        return Some(conn);
    }

    // Last resort for read-only directories or permissions: immutable URI mode.
    let encoded = percent_encode_sqlite_uri_path(path.to_string_lossy().as_ref());
    let uri = format!("file:{encoded}?immutable=1");
    let conn = Connection::open_with_flags(
        uri,
        OpenFlags::SQLITE_OPEN_READ_ONLY
            | OpenFlags::SQLITE_OPEN_URI
            | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()?;
    let _ = conn.execute_batch("PRAGMA query_only = ON; PRAGMA busy_timeout = 100;");
    Some(conn)
}

/// Resolves Antigravity's `conversation_summaries.db` path from a transcript
/// path shaped like `<dataDir>/brain/<conversationId>/.system_generated/logs/transcript.jsonl`,
/// falling back to `~/.gemini/antigravity-cli/conversation_summaries.db`.
/// Canonical default on-disk store paths owned by `adeck-agent-core`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CanonicalStorePaths {
    pub codex_index_path: String,
    pub codex_state_path: String,
    pub traecli_index_path: String,
    pub traecli_state_path: String,
    pub opencode_db_path: String,
    pub antigravity_db_path: String,
}

/// Returns the canonical default store paths for the current user environment
/// (`CODEX_HOME`, `TRAE_CLI_HOME`, `HOME`).
pub fn canonical_store_paths() -> CanonicalStorePaths {
    CanonicalStorePaths {
        codex_index_path: default_codex_index_path().to_string_lossy().into_owned(),
        codex_state_path: default_codex_state_path().to_string_lossy().into_owned(),
        traecli_index_path: default_traecli_index_path().to_string_lossy().into_owned(),
        traecli_state_path: default_traecli_state_path().to_string_lossy().into_owned(),
        opencode_db_path: default_opencode_db_path().to_string_lossy().into_owned(),
        antigravity_db_path: antigravity_summaries_db_path(None, None)
            .to_string_lossy()
            .into_owned(),
    }
}

pub fn antigravity_summaries_db_path(
    transcript_path: Option<&str>,
    home_dir: Option<&str>,
) -> PathBuf {
    if let Some(tp) = transcript_path.filter(|s| !s.trim().is_empty()) {
        let components: Vec<_> = Path::new(tp).components().collect();
        if let Some(brain_idx) = components
            .iter()
            .rposition(|c| c.as_os_str() == "brain")
            && brain_idx > 0
        {
            let mut base = PathBuf::new();
            for comp in &components[..brain_idx] {
                base.push(comp.as_os_str());
            }
            return base.join("conversation_summaries.db");
        }
    }
    let home = home_dir
        .map(PathBuf::from)
        .unwrap_or_else(user_home_dir);
    home.join(".gemini/antigravity-cli/conversation_summaries.db")
}

/// Normalize provider identifiers to canonical keys used by the store.
pub fn normalize_provider(raw: &str) -> &'static str {
    match raw.trim().to_ascii_lowercase().as_str() {
        "codex" => "codex",
        "claude" | "claude-code" => "claude",
        "traecli" | "trae" | "traecn" | "traex" | "trae-cli" => "traecli",
        "agy" | "antigravity" | "google-antigravity" | "antigravity-cli" | "googleantigravity" => {
            "agy"
        }
        "cursor" | "cursor-cli" | "cursor-agent" => "cursor",
        "gemini" => "gemini",
        "opencode" | "open-code" => "opencode",
        _ => "",
    }
}

/// Cleans a candidate summary/preview title, rejecting blank text and the
/// literal `(untitled)` placeholder.
pub fn clean_summary_title(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("(untitled)") {
        return None;
    }
    Some(trimmed.to_string())
}

fn query_antigravity_summaries_db(database_path: &Path) -> Option<Vec<AntigravitySummaryRow>> {
    let conn = open_sqlite_readonly(database_path)?;
    let columns = table_columns(&conn, "conversation_summaries")?;
    if !columns.contains("conversation_id") {
        return None;
    }

    let select_expr = |col: &str, fallback_sql: &str| -> String {
        if columns.contains(col) {
            col.to_string()
        } else {
            fallback_sql.to_string()
        }
    };

    let order_clause = if columns.contains("last_modified_time") {
        " ORDER BY last_modified_time DESC"
    } else {
        ""
    };

    let sql = format!(
        "SELECT conversation_id, {}, {}, {}, {}, {}, {}, {}, {}, {}, {}, {} FROM conversation_summaries{};",
        select_expr("title", "''"),
        select_expr("preview", "''"),
        select_expr("last_modified_time", "''"),
        select_expr("workspace_uris", "''"),
        select_expr("status", "NULL"),
        select_expr("agent_name", "''"),
        select_expr("parent_conversation_id", "''"),
        select_expr("nesting_depth", "0"),
        select_expr("not_fully_idle", "NULL"),
        select_expr("killed", "0"),
        select_expr("has_waiting_steps", "0"),
        order_clause,
    );

    let mut stmt = conn.prepare(&sql).ok()?;
    let mut rows_iter = stmt.query([]).ok()?;
    let mut rows: Vec<AntigravitySummaryRow> = Vec::new();
    let mut child_counts: HashMap<String, usize> = HashMap::new();

    while let Ok(Some(row)) = rows_iter.next() {
        let Some(conversation_id) = col_non_empty_string(row, 0) else {
            continue;
        };
        let raw_title = col_string(row, 1).unwrap_or_default();
        let raw_preview = col_string(row, 2).unwrap_or_default();
        let raw_modified = col_string(row, 3).unwrap_or_default();
        let raw_workspaces = col_string(row, 4).unwrap_or_default();
        let status = col_non_empty_string(row, 5);
        let agent_name = col_string(row, 6)
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        let parent_conversation_id = col_string(row, 7)
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        let nesting_depth = row.get::<_, i64>(8).unwrap_or(0);
        let not_fully_idle = row.get::<_, Option<i64>>(9).ok().flatten().map(|v| v != 0);
        let killed = row
            .get::<_, Option<i64>>(10)
            .ok()
            .flatten()
            .map(|v| v != 0)
            .unwrap_or(false);
        let has_waiting_steps = row
            .get::<_, Option<i64>>(11)
            .ok()
            .flatten()
            .map(|v| v != 0)
            .unwrap_or(false);

        let cleaned_title = clean_summary_title(&raw_title);
        let cleaned_preview = clean_summary_title(&raw_preview);
        let (resolved_title, title_source, title_is_summary) = if let Some(ref t) = cleaned_title {
            (Some(t.clone()), Some("antigravityTitle".to_string()), true)
        } else if let Some(ref p) = cleaned_preview {
            (
                Some(p.clone()),
                Some("antigravityPreview".to_string()),
                false,
            )
        } else {
            (None, None, false)
        };

        let is_fully_idle = !has_waiting_steps
            && matches!(
                (status.as_deref(), not_fully_idle),
                (Some(st), Some(false)) if st.eq_ignore_ascii_case("CASCADE_RUN_STATUS_IDLE")
            );
        let is_subagent = (!parent_conversation_id.is_empty()
            && parent_conversation_id != conversation_id)
            || nesting_depth > 0;

        if !parent_conversation_id.is_empty() && parent_conversation_id != conversation_id {
            *child_counts
                .entry(parent_conversation_id.clone())
                .or_insert(0) += 1;
        }

        rows.push(AntigravitySummaryRow {
            conversation_id,
            title: cleaned_title,
            preview: cleaned_preview,
            resolved_title,
            title_source,
            title_is_summary,
            status,
            not_fully_idle,
            has_waiting_steps,
            killed,
            is_fully_idle,
            agent_name,
            parent_conversation_id,
            nesting_depth,
            is_subagent,
            direct_child_count: 0,
            workspace_paths: parse_workspace_uris(&raw_workspaces),
            last_modified_secs: parse_timestamp_secs(&raw_modified),
        });
    }

    for row in &mut rows {
        row.direct_child_count = child_counts.get(&row.conversation_id).copied().unwrap_or(0);
    }

    Some(rows)
}

/// Antigravity `steps.status` codes observed in `conversations/<id>.db`.
const AGY_STEP_DONE: i64 = 3;
const AGY_STEP_CANCELLED: i64 = 6;
const AGY_STEP_FAILED: i64 = 7;
const AGY_STEP_WAITING_FOR_USER: i64 = 9;

/// Classify Antigravity trajectory state from requested open tool steps and the
/// latest step in `conversations/<id>.db`.
pub fn classify_antigravity_steps_state(
    open_steps: &[i64],
    statuses: &HashMap<i64, i64>,
    last_step_index: Option<i64>,
    last_step_status: Option<i64>,
) -> (String, Option<i64>) {
    if open_steps.is_empty() {
        // When no tool call is open (e.g. user pressed Esc mid-thinking), a
        // trailing cancelled step (`status == 6`) proves the turn was cut.
        if last_step_status == Some(AGY_STEP_CANCELLED) {
            return ("turn_cut".to_string(), None);
        }
        return ("unknown".to_string(), None);
    }

    let mut sorted_open: Vec<i64> = open_steps.to_vec();
    sorted_open.sort_unstable();
    sorted_open.dedup();

    if let Some(&waiting) = sorted_open
        .iter()
        .find(|idx| statuses.get(idx) == Some(&AGY_STEP_WAITING_FOR_USER))
    {
        return ("waiting_for_user".to_string(), Some(waiting));
    }

    let known: Vec<i64> = sorted_open
        .iter()
        .filter_map(|idx| statuses.get(idx).copied())
        .collect();
    if known.len() != sorted_open.len() {
        return ("unknown".to_string(), None);
    }

    let all_ended = known
        .iter()
        .all(|s| matches!(*s, AGY_STEP_DONE | AGY_STEP_CANCELLED | AGY_STEP_FAILED));
    if !all_ended {
        return ("running".to_string(), None);
    }

    let cut = known
        .iter()
        .any(|s| matches!(*s, AGY_STEP_CANCELLED | AGY_STEP_FAILED));
    if cut
        && let Some(last) = last_step_index
        && sorted_open.contains(&last)
    {
        return ("turn_cut".to_string(), None);
    }

    ("unknown".to_string(), None)
}

fn read_antigravity_steps(database_path: &Path, steps: &[i64]) -> Option<AntigravityStepsSnapshot> {
    if !database_path.exists() {
        return None;
    }
    let conn = open_sqlite_readonly(database_path)?;
    let columns = table_columns(&conn, "steps")?;
    if !columns.contains("idx") || !columns.contains("status") {
        return None;
    }

    let has_step_type = columns.contains("step_type");
    let step_type_expr = if has_step_type { "step_type" } else { "NULL" };

    let step_set: HashSet<i64> = steps.iter().copied().collect();
    let mut sorted_steps: Vec<i64> = step_set.iter().copied().collect();
    sorted_steps.sort_unstable();

    let sql = if sorted_steps.is_empty() {
        format!(
            "SELECT idx, status, {step_type_expr} FROM steps ORDER BY idx DESC LIMIT 1;"
        )
    } else {
        let in_list = sorted_steps
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
            .join(",");
        format!(
            "SELECT idx, status, {step_type_expr} FROM steps WHERE idx IN ({in_list}) OR idx = (SELECT MAX(idx) FROM steps);"
        )
    };
    let mut stmt = conn.prepare(&sql).ok()?;
    let mut rows = stmt.query([]).ok()?;

    let mut statuses: HashMap<i64, i64> = HashMap::new();
    let mut last_step_index: Option<i64> = None;
    let mut last_step_type: Option<i64> = None;
    let mut last_step_status: Option<i64> = None;

    while let Ok(Some(row)) = rows.next() {
        let idx: i64 = row.get(0).ok()?;
        let status: i64 = row.get(1).ok()?;
        let step_type: Option<i64> = row.get(2).ok().flatten();
        if step_set.contains(&idx) {
            statuses.insert(idx, status);
        }
        if last_step_index.is_none_or(|prev| idx >= prev) {
            last_step_index = Some(idx);
            last_step_type = step_type;
            last_step_status = Some(status);
        }
    }

    let (reconciled_state, waiting_step) = classify_antigravity_steps_state(
        &sorted_steps,
        &statuses,
        last_step_index,
        last_step_status,
    );

    Some(AntigravityStepsSnapshot {
        statuses,
        last_step_index,
        last_step_type,
        last_step_status,
        reconciled_state,
        waiting_step,
    })
}

fn resolve_state_thread_row(
    name: Option<String>,
    title: Option<String>,
    first_user_message: Option<String>,
    is_traecli: bool,
) -> Option<ResolvedSessionTitle> {
    let summary_source = if is_traecli {
        "traeCliThreadName"
    } else {
        "codexThreadName"
    };
    let prompt_source = if is_traecli {
        "traeCliFirstPrompt"
    } else {
        "codexFirstPrompt"
    };

    if let Some(explicit_name) =
        name.filter(|s| !crate::transcript_signals::is_codex_injected_context(s))
    {
        return Some(ResolvedSessionTitle {
            title: explicit_name,
            source: summary_source.to_string(),
            is_summary: true,
        });
    }

    let clean_prompt =
        first_user_message.filter(|s| !crate::transcript_signals::is_codex_injected_context(s));
    if let Some(clean_title) =
        title.filter(|s| !crate::transcript_signals::is_codex_injected_context(s))
    {
        let equals_prompt = clean_prompt
            .as_deref()
            .is_some_and(|p| p.trim() == clean_title.trim());
        if equals_prompt {
            return Some(ResolvedSessionTitle {
                title: clean_title,
                source: prompt_source.to_string(),
                is_summary: false,
            });
        }
        return Some(ResolvedSessionTitle {
            title: clean_title,
            source: summary_source.to_string(),
            is_summary: true,
        });
    }

    clean_prompt.map(|prompt| ResolvedSessionTitle {
        title: prompt,
        source: prompt_source.to_string(),
        is_summary: false,
    })
}

fn state_db_single_title(
    session_id: &str,
    database_path: &Path,
    is_traecli: bool,
) -> Option<ResolvedSessionTitle> {
    let conn = open_sqlite_readonly(database_path)?;
    let cols = table_columns(&conn, "threads")?;
    let name_expr = if cols.contains("name") {
        "name"
    } else {
        "NULL"
    };
    let title_expr = if cols.contains("title") {
        "title"
    } else {
        "NULL"
    };
    let first_expr = if cols.contains("first_user_message") {
        "first_user_message"
    } else {
        "NULL"
    };
    let sql = format!(
        "SELECT {name_expr}, {title_expr}, {first_expr} FROM threads WHERE id = ?1 LIMIT 1;"
    );
    let mut stmt = conn.prepare(&sql).ok()?;
    let mut rows = stmt.query([session_id]).ok()?;
    let row = rows.next().ok()??;
    resolve_state_thread_row(
        col_non_empty_string(row, 0),
        col_non_empty_string(row, 1),
        col_non_empty_string(row, 2),
        is_traecli,
    )
}

fn read_all_state_db_titles(
    database_path: &Path,
    is_traecli: bool,
) -> HashMap<String, ResolvedSessionTitle> {
    let mut out = HashMap::new();
    let Some(conn) = open_sqlite_readonly(database_path) else {
        return out;
    };
    let Some(cols) = table_columns(&conn, "threads") else {
        return out;
    };
    if !cols.contains("id") {
        return out;
    }
    let name_expr = if cols.contains("name") {
        "name"
    } else {
        "NULL"
    };
    let title_expr = if cols.contains("title") {
        "title"
    } else {
        "NULL"
    };
    let first_expr = if cols.contains("first_user_message") {
        "first_user_message"
    } else {
        "NULL"
    };
    let sql = format!("SELECT id, {name_expr}, {title_expr}, {first_expr} FROM threads;");
    let Ok(mut stmt) = conn.prepare(&sql) else {
        return out;
    };
    let Ok(mut rows) = stmt.query([]) else {
        return out;
    };
    while let Ok(Some(row)) = rows.next() {
        let Some(id) = col_non_empty_string(row, 0) else {
            continue;
        };
        if let Some(resolved) = resolve_state_thread_row(
            col_non_empty_string(row, 1),
            col_non_empty_string(row, 2),
            col_non_empty_string(row, 3),
            is_traecli,
        ) {
            out.insert(id, resolved);
        }
    }
    out
}

/// Extracts Claude's explicit custom title (`custom-title`) or AI-generated
/// title (`ai-title`) from the head and tail 64KB windows of a JSONL transcript.
pub fn claude_title_from_transcript(path: &Path) -> Option<ResolvedSessionTitle> {
    let mut file = File::open(path).ok()?;
    let file_size = file.metadata().ok()?.len();
    let read_size = file_size.min(CLAUDE_TITLE_WINDOW_BYTES) as usize;

    let mut head_buf = vec![0u8; read_size];
    file.seek(SeekFrom::Start(0)).ok()?;
    file.read_exact(&mut head_buf).ok()?;

    let tail_buf = if file_size > read_size as u64 {
        let mut buf = vec![0u8; read_size];
        file.seek(SeekFrom::Start(file_size - read_size as u64))
            .ok()?;
        file.read_exact(&mut buf).ok()?;
        buf
    } else {
        head_buf.clone()
    };

    let head = String::from_utf8_lossy(&head_buf);
    let tail = String::from_utf8_lossy(&tail_buf);

    let (tail_custom, tail_ai) = latest_claude_titles(&tail);
    let (head_custom, head_ai) = latest_claude_titles(&head);

    if let Some(custom) = tail_custom.or(head_custom) {
        return Some(ResolvedSessionTitle {
            title: custom,
            source: "claudeCustomTitle".to_string(),
            is_summary: true,
        });
    }
    if let Some(ai) = tail_ai.or(head_ai) {
        return Some(ResolvedSessionTitle {
            title: ai,
            source: "claudeAiTitle".to_string(),
            is_summary: true,
        });
    }
    None
}

fn latest_claude_titles(contents: &str) -> (Option<String>, Option<String>) {
    let mut latest_custom: Option<String> = None;
    let mut latest_ai: Option<String> = None;

    for line in contents.lines() {
        let Ok(val) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        match val.get("type").and_then(|v| v.as_str()) {
            Some("custom-title") => {
                if let Some(t) = val
                    .get("customTitle")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    latest_custom = Some(t.to_string());
                }
            }
            Some("ai-title") => {
                if let Some(t) = val
                    .get("aiTitle")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    latest_ai = Some(t.to_string());
                }
            }
            _ => {}
        }
    }

    (latest_custom, latest_ai)
}

/// Parses Codex's `session_index.jsonl`, keeping the most recent `thread_name`
/// per session ID.
pub fn parse_codex_thread_names(contents: &str) -> HashMap<String, String> {
    #[derive(Deserialize)]
    struct Entry {
        id: String,
        thread_name: Option<String>,
        updated_at: Option<String>,
    }

    let mut latest: HashMap<String, (f64, String)> = HashMap::new();
    for line in contents.lines() {
        let Ok(entry) = serde_json::from_str::<Entry>(line) else {
            continue;
        };
        let Some(raw_title) = entry.thread_name else {
            continue;
        };
        let trimmed = raw_title.trim();
        if trimmed.is_empty() {
            continue;
        }
        let updated_secs = entry
            .updated_at
            .as_deref()
            .and_then(parse_timestamp_secs)
            .unwrap_or(f64::NEG_INFINITY);
        if let Some((existing_secs, _)) = latest.get(&entry.id)
            && *existing_secs > updated_secs
        {
            continue;
        }
        latest.insert(entry.id, (updated_secs, trimmed.to_string()));
    }
    latest.into_iter().map(|(k, (_, v))| (k, v)).collect()
}

fn claude_project_dir_encoded(cwd: &str) -> String {
    let mut trimmed = cwd;
    while trimmed.len() > 1 && trimmed.ends_with('/') {
        trimmed = &trimmed[..trimmed.len() - 1];
    }
    trimmed
        .chars()
        .map(|ch| {
            if ch.is_ascii_alphanumeric() {
                ch
            } else {
                '-'
            }
        })
        .collect()
}

fn claude_transcript_path(session_id: &str, cwd: &str) -> Option<PathBuf> {
    let encoded = claude_project_dir_encoded(cwd);
    Some(
        user_home_dir()
            .join(".claude/projects")
            .join(encoded)
            .join(format!("{session_id}.jsonl")),
    )
}

fn default_codex_index_path() -> PathBuf {
    user_home_dir().join(".codex/session_index.jsonl")
}

fn default_codex_state_path() -> PathBuf {
    user_home_dir().join(".codex/state_5.sqlite")
}

fn default_opencode_db_path() -> PathBuf {
    user_home_dir().join(".local/share/opencode/opencode.db")
}

fn first_string_recursively(val: &Value, key: &str) -> Option<String> {
    match val {
        Value::Object(map) => {
            if let Some(s) = map
                .get(key)
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                return Some(s.to_string());
            }
            for child in map.values() {
                if let Some(found) = first_string_recursively(child, key) {
                    return Some(found);
                }
            }
            None
        }
        Value::Array(items) => {
            for child in items {
                if let Some(found) = first_string_recursively(child, key) {
                    return Some(found);
                }
            }
            None
        }
        _ => None,
    }
}

fn default_traecli_home_dir() -> PathBuf {
    if let Ok(raw) = std::env::var("TRAE_CLI_HOME") {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            return expand_tilde(trimmed);
        }
    }
    user_home_dir().join(".trae/cli")
}

fn default_traecli_state_path() -> PathBuf {
    default_traecli_home_dir().join("state_5.sqlite")
}

fn default_traecli_index_path() -> PathBuf {
    default_traecli_home_dir().join("session_index.jsonl")
}

fn user_home_dir() -> PathBuf {
    std::env::var("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|_| PathBuf::from("/"))
}

fn expand_tilde(path: &str) -> PathBuf {
    if path == "~" {
        return user_home_dir();
    }
    if let Some(rest) = path.strip_prefix("~/") {
        return user_home_dir().join(rest);
    }
    PathBuf::from(path)
}

fn table_columns(conn: &Connection, table_name: &str) -> Option<HashSet<String>> {
    let sql = format!("PRAGMA table_info({table_name});");
    let mut stmt = conn.prepare(&sql).ok()?;
    let mut rows = stmt.query([]).ok()?;
    let mut cols = HashSet::new();
    while let Ok(Some(row)) = rows.next() {
        if let Ok(name) = row.get::<_, String>(1) {
            cols.insert(name);
        }
    }
    if cols.is_empty() {
        None
    } else {
        Some(cols)
    }
}

fn col_string(row: &rusqlite::Row<'_>, idx: usize) -> Option<String> {
    row.get::<_, Option<String>>(idx).ok().flatten()
}

fn col_non_empty_string(row: &rusqlite::Row<'_>, idx: usize) -> Option<String> {
    let raw = col_string(row, idx)?;
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

fn parse_workspace_uris(raw: &str) -> Vec<String> {
    let Ok(uris) = serde_json::from_str::<Vec<String>>(raw) else {
        return Vec::new();
    };
    uris.into_iter()
        .filter_map(|uri| {
            let trimmed = uri.trim();
            if trimmed.is_empty() {
                return None;
            }
            if let Some(rest) = trimmed.strip_prefix("file://") {
                // Handle both `file:///path` and `file://localhost/path`.
                let path_part = rest.strip_prefix("localhost").unwrap_or(rest);
                if path_part.starts_with('/') {
                    return Some(percent_decode_path(path_part));
                }
                return None;
            }
            if trimmed.starts_with('/') {
                Some(trimmed.to_string())
            } else {
                None
            }
        })
        .collect()
}

fn parse_timestamp_secs(raw: &str) -> Option<f64> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.starts_with("0001-01-01") {
        return None;
    }
    let normalized = if trimmed.contains(' ') && !trimmed.contains('T') {
        trimmed.replacen(' ', "T", 1)
    } else {
        trimmed.to_string()
    };
    let dt = DateTime::parse_from_rfc3339(&normalized).ok()?;
    let secs = dt.timestamp() as f64 + (dt.timestamp_subsec_nanos() as f64 / 1_000_000_000.0);
    Some(secs)
}

fn percent_decode_path(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(h), Some(l)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
        {
            out.push((h << 4) | l);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn percent_encode_sqlite_uri_path(path: &str) -> String {
    let mut out = String::with_capacity(path.len());
    for byte in path.as_bytes() {
        match *byte {
            b'?' => out.push_str("%3F"),
            b'#' => out.push_str("%23"),
            b'%' => out.push_str("%25"),
            _ => out.push(*byte as char),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "adeck-session-store-{label}-{}",
            std::time::SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn antigravity_title_falls_back_to_preview_and_upgrades_on_title_generation() {
        let dir = temp_dir("agy-preview");
        let db_path = dir.join("conversation_summaries.db");
        let conn = Connection::open(&db_path).unwrap();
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
                killed INTEGER NOT NULL DEFAULT 0,
                has_waiting_steps INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO conversation_summaries VALUES
                ('conv-preview', '', 'hi', '2026-12-25 11:45:16+00:00', '[\"file:///Users/dev/adeck\"]', 'CASCADE_RUN_STATUS_RUNNING', 'antigravity', '', 0, 1, 0, 0),
                ('conv-titled', '性能优化', 'hi', '2026-12-25 11:46:00+00:00', '[\"file:///Users/dev/adeck\"]', 'CASCADE_RUN_STATUS_IDLE', 'antigravity', '', 0, 0, 0, 0),
                ('conv-waiting', 'Approve', 'hi', '2026-12-25 11:46:00+00:00', '[]', 'CASCADE_RUN_STATUS_IDLE', 'antigravity', '', 0, 0, 0, 1),
                ('conv-empty', '   ', '(untitled)', '2026-12-25 11:46:00+00:00', '[]', 'CASCADE_RUN_STATUS_IDLE', '', '', 0, 0, 0, 0),
                ('conv-child', 'Research', '', '2026-12-25 11:46:05+00:00', '[]', 'CASCADE_RUN_STATUS_IDLE', 'research', 'conv-titled', 1, 0, 0, 0);",
        )
        .unwrap();
        drop(conn);

        let store = AgentSessionStore::new();
        let summaries = store.antigravity_summaries(
            &[
                "conv-preview".into(),
                "conv-titled".into(),
                "conv-waiting".into(),
                "conv-empty".into(),
                "conv-child".into(),
            ],
            &db_path,
        );

        let preview_row = &summaries["conv-preview"];
        assert_eq!(preview_row.title, None);
        assert_eq!(preview_row.preview.as_deref(), Some("hi"));
        assert_eq!(preview_row.resolved_title.as_deref(), Some("hi"));
        assert_eq!(
            preview_row.title_source.as_deref(),
            Some("antigravityPreview")
        );
        assert!(!preview_row.title_is_summary);
        assert!(!preview_row.is_fully_idle);
        assert!(!preview_row.is_subagent);
        assert_eq!(preview_row.workspace_paths, vec!["/Users/dev/adeck"]);

        let titled_row = &summaries["conv-titled"];
        assert_eq!(titled_row.title.as_deref(), Some("性能优化"));
        assert_eq!(titled_row.resolved_title.as_deref(), Some("性能优化"));
        assert_eq!(titled_row.title_source.as_deref(), Some("antigravityTitle"));
        assert!(titled_row.title_is_summary);
        assert!(titled_row.is_fully_idle);
        assert!(!titled_row.has_waiting_steps);
        assert_eq!(titled_row.direct_child_count, 1);

        let waiting_row = &summaries["conv-waiting"];
        assert!(waiting_row.has_waiting_steps);
        assert!(!waiting_row.is_fully_idle);

        let empty_row = &summaries["conv-empty"];
        assert_eq!(empty_row.resolved_title, None);
        assert_eq!(empty_row.title_source, None);

        let child_row = &summaries["conv-child"];
        assert!(child_row.is_subagent);
        assert_eq!(child_row.parent_conversation_id, "conv-titled");

        let resolved = store
            .resolve_title(
                "google-antigravity",
                "conv-preview",
                None,
                None,
                Some(db_path.to_str().unwrap()),
            )
            .unwrap();
        assert_eq!(resolved.title, "hi");
        assert_eq!(resolved.source, "antigravityPreview");
        assert!(!resolved.is_summary);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn antigravity_reads_cleanly_closed_wal_without_shm() {
        let dir = temp_dir("agy-wal");
        let db_path = dir.join("conversation_summaries.db");
        let conn = Connection::open(&db_path).unwrap();
        conn.execute_batch(
            "PRAGMA journal_mode = WAL;
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT
            );
            INSERT INTO conversation_summaries VALUES ('c1', 'WAL Title');
            PRAGMA wal_checkpoint(TRUNCATE);",
        )
        .unwrap();
        drop(conn);

        let _ = fs::remove_file(format!("{}-shm", db_path.display()));
        let _ = fs::remove_file(format!("{}-wal", db_path.display()));

        let store = AgentSessionStore::new();
        let rows = store.antigravity_all_summaries(&db_path).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].resolved_title.as_deref(), Some("WAL Title"));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn antigravity_steps_reader_extracts_requested_and_max_index() {
        let dir = temp_dir("agy-steps");
        let db_path = dir.join("conv-42.db");
        let conn = Connection::open(&db_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, status INTEGER);
            INSERT INTO steps VALUES (1, 3), (4, 9), (7, 2);",
        )
        .unwrap();
        drop(conn);

        let store = AgentSessionStore::new();
        let snap = store.antigravity_steps(&db_path, &[4]).unwrap();
        assert_eq!(snap.statuses.get(&4), Some(&9));
        assert_eq!(snap.last_step_index, Some(7));
        assert_eq!(snap.last_step_status, Some(2));
        assert_eq!(snap.reconciled_state, "waiting_for_user");
        assert_eq!(snap.waiting_step, Some(4));

        // Empty requested steps checks the latest trajectory step for mid-thinking cancel.
        let conn = Connection::open(&db_path).unwrap();
        conn.execute_batch("INSERT INTO steps VALUES (8, 6);")
            .unwrap();
        drop(conn);
        let cut_snap = store.antigravity_steps(&db_path, &[]).unwrap();
        assert_eq!(cut_snap.last_step_index, Some(8));
        assert_eq!(cut_snap.last_step_status, Some(6));
        assert_eq!(cut_snap.reconciled_state, "turn_cut");
        assert_eq!(cut_snap.waiting_step, None);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn traecli_codex_and_claude_title_resolution() {
        let dir = temp_dir("multi-provider");
        let store = AgentSessionStore::new();

        // TraeCLI
        let trae_db = dir.join("state_5.sqlite");
        let conn = Connection::open(&trae_db).unwrap();
        conn.execute_batch(
            "CREATE TABLE threads (id TEXT PRIMARY KEY, title TEXT, first_user_message TEXT);
            INSERT INTO threads VALUES ('t1', 'Summary Title', 'First prompt'), ('t2', '', 'Fallback prompt');",
        )
        .unwrap();
        drop(conn);

        let t1 = store
            .resolve_title("traecli", "t1", None, None, Some(trae_db.to_str().unwrap()))
            .unwrap();
        assert_eq!(t1.title, "Summary Title");
        assert_eq!(t1.source, "traeCliThreadName");
        assert!(t1.is_summary);

        let t2 = store
            .resolve_title("traecli", "t2", None, None, Some(trae_db.to_str().unwrap()))
            .unwrap();
        assert_eq!(t2.title, "Fallback prompt");
        assert_eq!(t2.source, "traeCliFirstPrompt");
        assert!(!t2.is_summary);

        // Codex
        let codex_idx = dir.join("session_index.jsonl");
        fs::write(
            &codex_idx,
            concat!(
                "{\"id\":\"cx1\",\"thread_name\":\"Old\",\"updated_at\":\"2026-12-20T00:00:00Z\"}\n",
                "{\"id\":\"cx1\",\"thread_name\":\"Newer\",\"updated_at\":\"2026-12-21T00:00:00Z\"}\n"
            ),
        )
        .unwrap();
        let cx = store
            .resolve_title("codex", "cx1", None, None, Some(codex_idx.to_str().unwrap()))
            .unwrap();
        assert_eq!(cx.title, "Newer");
        assert_eq!(cx.source, "codexThreadName");

        // Claude
        let claude_log = dir.join("sess-cl.jsonl");
        fs::write(
            &claude_log,
            concat!(
                "{\"type\":\"ai-title\",\"aiTitle\":\"Auto Name\"}\n",
                "{\"type\":\"custom-title\",\"customTitle\":\"Custom Name\"}\n"
            ),
        )
        .unwrap();
        let cl = store
            .resolve_title(
                "claude",
                "sess-cl",
                None,
                Some(claude_log.to_str().unwrap()),
                None,
            )
            .unwrap();
        assert_eq!(cl.title, "Custom Name");
        assert_eq!(cl.source, "claudeCustomTitle");

        // Unified thread_titles merging session_index.jsonl and state_5.sqlite
        let trae_db_v2 = dir.join("trae_state_v2.sqlite");
        let conn2 = Connection::open(&trae_db_v2).unwrap();
        conn2
            .execute_batch(
                "CREATE TABLE threads (id TEXT PRIMARY KEY, name TEXT, title TEXT, first_user_message TEXT);
                INSERT INTO threads VALUES
                    ('s1', NULL, 'Same prompt', 'Same prompt'),
                    ('s2', 'Explicit DB Name', 'Prompt 2', 'Prompt 2'),
                    ('s3', NULL, 'DB Summary', 'Longer prompt 3'),
                    ('s4', NULL, '<turn_aborted> interrupted', 'Real fallback 4');",
            )
            .unwrap();
        drop(conn2);

        let trae_idx = dir.join("trae_session_index.jsonl");
        fs::write(
            &trae_idx,
            "{\"id\":\"s1\",\"thread_name\":\"Index Summary Override\",\"updated_at\":\"2026-12-22T00:00:00Z\"}\n",
        )
        .unwrap();

        let merged = store.thread_titles("traecli", Some(&trae_idx), Some(&trae_db_v2));
        let m1 = merged.get("s1").unwrap();
        assert_eq!(m1.title, "Index Summary Override");
        assert_eq!(m1.source, "traeCliThreadName");
        assert!(m1.is_summary);

        let m2 = merged.get("s2").unwrap();
        assert_eq!(m2.title, "Explicit DB Name");
        assert_eq!(m2.source, "traeCliThreadName");
        assert!(m2.is_summary);

        let m3 = merged.get("s3").unwrap();
        assert_eq!(m3.title, "DB Summary");
        assert_eq!(m3.source, "traeCliThreadName");
        assert!(m3.is_summary);

        let m4 = merged.get("s4").unwrap();
        assert_eq!(m4.title, "Real fallback 4");
        assert_eq!(m4.source, "traeCliFirstPrompt");
        assert!(!m4.is_summary);

        let codex_merged = store.thread_titles("codex", Some(&codex_idx), Some(&trae_db_v2));
        let cm1 = codex_merged.get("s1").unwrap();
        assert_eq!(cm1.title, "Same prompt");
        assert_eq!(cm1.source, "codexFirstPrompt");
        assert!(!cm1.is_summary);
        let cmx = codex_merged.get("cx1").unwrap();
        assert_eq!(cmx.title, "Newer");
        assert_eq!(cmx.source, "codexThreadName");
        assert!(cmx.is_summary);

        let _ = fs::remove_dir_all(&dir);
    }
}
