use std::collections::{HashMap, HashSet, VecDeque};
use std::convert::Infallible;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, UNIX_EPOCH};

use adeck_agent_core::checklist::{self, ChecklistToolMeta, SessionChecklist};
use adeck_agent_core::cursor_store::{
    self, CursorContextUsage, CursorStoreFreshness, CursorStoreMessage,
};
use adeck_agent_core::diffs::{self, CodeDiffRecord};
use adeck_agent_core::driver::StreamDecoder;
use adeck_agent_core::drivers::AgentRegistry;
use adeck_agent_core::incremental::{AdvanceOutcome, FileStatFingerprint, IncrementalSessionState};
use adeck_agent_core::ir::{
    CanonicalEvent, StreamFinishResult, TokenUsage, TranscriptMessage, TurnTiming, UsageTurn,
};
use adeck_agent_core::launch_flags::{self, ExtractedAgentInvocation};
use adeck_agent_core::process_argv;
use adeck_agent_core::project_catalog::{self, ScannedRolloutSession};
use adeck_agent_core::question::PendingQuestion;
use adeck_agent_core::session_detail::{
    self, AgentDetailBuildParams, DEFAULT_LEGACY_MAX_PAYLOAD_BYTES,
    ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES, LiveTailMessage,
};
use adeck_agent_core::session_store::{self, AgentSessionStore};
use adeck_agent_core::subagents::{
    self, AgyInvokeSubagentMeta, ClaudeSubagentMeta, ClaudeSubagentStats, CodexRolloutStats,
    CodexRolloutSubagentMeta, CursorParentTaskCall, CursorSubagentStats, DiscoveredSubagentNode,
};
use adeck_agent_core::tools::ToolUseRecord;
use adeck_agent_core::transcript_paths;
use adeck_agent_core::transcript_signals::{
    self, AgyTranscriptMediaTurn, CodexRolloutRateLimitsSnapshot, LiveModelCatalogSnapshot,
    LiveModelOption, SessionMetadataCwdScanner, TranscriptSignals,
};
use adeck_agent_core::turn_state::{self, JsonlFileTailer};
use axum::extract::{Path as AxumPath, Query, State};
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::sse::{Event as SseEvent, KeepAlive, Sse};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::{Mutex, Semaphore, broadcast, mpsc};
use tokio::task::JoinSet;
use tokio_stream::StreamExt as _;
use tokio_stream::wrappers::{BroadcastStream, ReceiverStream};
use uuid::Uuid;

use crate::api::ApiError;
use crate::state::AppContext;

const MAX_CACHE_ENTRIES: usize = 128;
const PARSE_CACHE_MAX_BYTES: usize = 24 * 1024 * 1024;
const PARSE_CACHE_IDLE_TTL: Duration = Duration::from_secs(10 * 60);
const MAX_SESSION_STATES: usize = 64;
const SESSION_STATE_IDLE_TTL: Duration = Duration::from_secs(15 * 60);
const CACHE_SWEEP_INTERVAL: Duration = Duration::from_secs(5 * 60);
const HISTORY_INDEX_RETAIN_TTL: Duration = Duration::from_secs(60);
const MAX_BATCH_ITEMS: usize = 256;
const MAX_ACTIVE_DECODERS: usize = 256;
const MAX_ACTIVE_CWD_SCANNERS: usize = 128;
const STREAM_IDLE_TTL: Duration = Duration::from_secs(30 * 60);
const SESSION_WATCH_POLL_INTERVAL: Duration = Duration::from_millis(150);
const HISTORY_INDEX_CACHE_TTL: Duration = Duration::from_secs(5);
const DEFAULT_HISTORY_INDEX_MAX_TOTAL: usize = 1_500;
const HARD_HISTORY_INDEX_MAX_TOTAL: usize = 3_000;
const MAX_HISTORY_TITLE_CHARS: usize = 160;

/// File stat fingerprint used for ETag validation and parse-cache invalidation.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct FileFingerprint {
    mtime_ns: u128,
    size: u64,
    wal_mtime_ns: u128,
    wal_size: u64,
}

impl FileFingerprint {
    fn for_path(path: &Path) -> Option<Self> {
        // OpenCode transcripts encode `<sqlite_path>#<session_id>`.
        let actual_path = match path.to_str().and_then(|s| s.split_once('#')) {
            Some((db_part, _)) => Path::new(db_part),
            None => path,
        };
        let meta = std::fs::metadata(actual_path).ok()?;
        let mtime_ns = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let size = meta.len();

        let wal_path = PathBuf::from(format!("{}-wal", actual_path.display()));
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

    fn etag(&self) -> String {
        if self.wal_size > 0 || self.wal_mtime_ns > 0 {
            format!(
                "{:x}-{:x}-{:x}-{:x}",
                self.mtime_ns, self.size, self.wal_mtime_ns, self.wal_size
            )
        } else {
            format!("{:x}-{:x}", self.mtime_ns, self.size)
        }
    }
}

struct CachedParseEntry {
    value: Arc<Value>,
    estimated_bytes: usize,
    last_used: Instant,
}

fn estimate_json_value_bytes(value: &Value) -> usize {
    match value {
        Value::Null | Value::Bool(_) => 16,
        Value::Number(_) => 24,
        Value::String(s) => 24 + s.len(),
        Value::Array(arr) => {
            24 + arr
                .iter()
                .map(estimate_json_value_bytes)
                .fold(0usize, |acc, n| acc.saturating_add(n))
        }
        Value::Object(map) => {
            32 + map
                .iter()
                .map(|(k, v)| 24 + k.len() + estimate_json_value_bytes(v))
                .fold(0usize, |acc, n| acc.saturating_add(n))
        }
    }
}

/// Bounded LRU cache keyed by `(cache_key, fingerprint_etag)` enforcing both an
/// entry count cap, an estimated memory byte budget, and an idle TTL so long-running
/// daemons reclaim parsed transcript JSON payloads automatically.
struct BoundedParseCache {
    order: VecDeque<String>,
    entries: HashMap<String, CachedParseEntry>,
    max_entries: usize,
    max_bytes: usize,
    idle_ttl: Duration,
    total_bytes: usize,
}

impl BoundedParseCache {
    fn new(max_entries: usize) -> Self {
        Self::with_limits(max_entries, PARSE_CACHE_MAX_BYTES, PARSE_CACHE_IDLE_TTL)
    }

    fn with_limits(max_entries: usize, max_bytes: usize, idle_ttl: Duration) -> Self {
        Self {
            order: VecDeque::with_capacity(max_entries),
            entries: HashMap::with_capacity(max_entries),
            max_entries,
            max_bytes,
            idle_ttl,
            total_bytes: 0,
        }
    }

    fn touch_order(&mut self, key: &str) {
        if let Some(pos) = self.order.iter().position(|k| k == key) {
            self.order.remove(pos);
        }
        self.order.push_back(key.to_string());
    }

    fn remove_entry(&mut self, key: &str) {
        if let Some(removed) = self.entries.remove(key) {
            self.total_bytes = self.total_bytes.saturating_sub(removed.estimated_bytes);
        }
    }

    fn get(&mut self, key: &str) -> Option<Arc<Value>> {
        let now = Instant::now();
        if let Some(entry) = self.entries.get_mut(key) {
            if now.duration_since(entry.last_used) >= self.idle_ttl {
                self.remove_entry(key);
                self.order.retain(|k| k != key);
                return None;
            }
            entry.last_used = now;
            let val = Arc::clone(&entry.value);
            self.touch_order(key);
            return Some(val);
        }
        None
    }

    fn insert(&mut self, key: String, value: Arc<Value>) {
        let now = Instant::now();
        self.evict_expired(now);
        let estimated_bytes = estimate_json_value_bytes(&value);
        // Never retain a single oversized response exceeding half the total cache budget.
        if estimated_bytes > self.max_bytes / 2 {
            return;
        }
        if self.entries.contains_key(&key) {
            self.remove_entry(&key);
            self.order.retain(|k| k != &key);
        }
        while !self.entries.is_empty()
            && (self.entries.len() >= self.max_entries
                || self.total_bytes.saturating_add(estimated_bytes) > self.max_bytes)
        {
            if let Some(oldest) = self.order.pop_front() {
                self.remove_entry(&oldest);
            } else {
                break;
            }
        }
        self.total_bytes = self.total_bytes.saturating_add(estimated_bytes);
        self.order.push_back(key.clone());
        self.entries.insert(
            key,
            CachedParseEntry {
                value,
                estimated_bytes,
                last_used: now,
            },
        );
    }

    fn evict_expired(&mut self, now: Instant) -> usize {
        let before = self.entries.len();
        let expired_keys: Vec<String> = self
            .entries
            .iter()
            .filter(|(_, entry)| now.duration_since(entry.last_used) >= self.idle_ttl)
            .map(|(k, _)| k.clone())
            .collect();
        for key in expired_keys {
            self.remove_entry(&key);
        }
        if self.entries.len() != before {
            self.order.retain(|k| self.entries.contains_key(k));
        }
        before.saturating_sub(self.entries.len())
    }

    fn remove_matching_path(&mut self, path: &str) -> usize {
        if path.is_empty() {
            return 0;
        }
        let before = self.entries.len();
        let matching: Vec<String> = self
            .entries
            .keys()
            .filter(|k| k.contains(path))
            .cloned()
            .collect();
        for key in matching {
            self.remove_entry(&key);
        }
        self.order.retain(|k| self.entries.contains_key(k));
        before.saturating_sub(self.entries.len())
    }
}

struct CachedSessionStateEntry {
    state: Arc<Mutex<IncrementalSessionState>>,
    last_used: Instant,
}

/// Bounded LRU cache of typed `IncrementalSessionState` instances keyed by
/// `(canonical_agent, path)` with idle TTL reclamation. Each entry owns its own
/// `tokio::sync::Mutex` so distinct sessions parse in parallel while idle
/// transcripts are evicted cleanly rather than accumulating over multi-day uptimes.
struct BoundedSessionStateCache {
    order: VecDeque<(String, String)>,
    entries: HashMap<(String, String), CachedSessionStateEntry>,
    max_entries: usize,
    idle_ttl: Duration,
}

impl BoundedSessionStateCache {
    fn new(max_entries: usize) -> Self {
        Self::with_limits(max_entries, SESSION_STATE_IDLE_TTL)
    }

    fn with_limits(max_entries: usize, idle_ttl: Duration) -> Self {
        Self {
            order: VecDeque::with_capacity(max_entries),
            entries: HashMap::with_capacity(max_entries),
            max_entries,
            idle_ttl,
        }
    }

    fn touch_order(&mut self, key: &(String, String)) {
        if let Some(pos) = self.order.iter().position(|k| k == key) {
            self.order.remove(pos);
        }
        self.order.push_back(key.clone());
    }

    fn get_or_create(
        &mut self,
        canonical_agent: &str,
        path: &str,
    ) -> Arc<Mutex<IncrementalSessionState>> {
        let now = Instant::now();
        let key = (canonical_agent.to_string(), path.to_string());
        if let Some(existing) = self.entries.get_mut(&key) {
            existing.last_used = now;
            let state = Arc::clone(&existing.state);
            self.touch_order(&key);
            return state;
        }
        while self.entries.len() >= self.max_entries {
            if let Some(oldest) = self.order.pop_front() {
                self.entries.remove(&oldest);
            } else {
                break;
            }
        }
        let state = Arc::new(Mutex::new(IncrementalSessionState::new(
            canonical_agent.to_string(),
            PathBuf::from(path),
        )));
        self.order.push_back(key.clone());
        self.entries.insert(
            key,
            CachedSessionStateEntry {
                state: Arc::clone(&state),
                last_used: now,
            },
        );
        state
    }

    fn evict_expired(
        &mut self,
        now: Instant,
        protected_keys: &HashSet<(String, String)>,
    ) -> usize {
        let before = self.entries.len();
        self.entries.retain(|key, entry| {
            protected_keys.contains(key) || now.duration_since(entry.last_used) < self.idle_ttl
        });
        if self.entries.len() != before {
            self.order.retain(|k| self.entries.contains_key(k));
        }
        before.saturating_sub(self.entries.len())
    }

    fn remove_matching_path(&mut self, path: &str) -> usize {
        if path.is_empty() {
            return 0;
        }
        let before = self.entries.len();
        self.entries.retain(|(_, entry_path), _| entry_path != path);
        self.order.retain(|k| self.entries.contains_key(k));
        before.saturating_sub(self.entries.len())
    }
}

/// Event broadcast internally by a shared `SessionWatchHub` watcher task.
#[derive(Debug, Clone)]
struct SessionWatchBroadcast {
    etag: Option<String>,
    revision: u64,
    byte_offset: u64,
    is_delta: bool,
    tools: Arc<Vec<ToolUseRecord>>,
    tools_total: usize,
    diffs: Arc<Vec<CodeDiffRecord>>,
    diffs_total: usize,
    usage: Option<TokenUsage>,
    checklist: Option<SessionChecklist>,
    checklists: Vec<SessionChecklist>,
    pending_question: Option<PendingQuestion>,
    subagents_changed: bool,
}

type SessionWatchKey = (String, String, Option<String>);

struct ManagedStreamDecoder {
    decoder: Box<dyn StreamDecoder>,
    last_used: Instant,
}

struct ManagedCwdScanner {
    scanner: SessionMetadataCwdScanner,
    last_used: Instant,
}

/// Shared, concurrency-bounded service wrapping `adeck-agent-core` for HTTP/TCP consumers.
/// - Heavy disk I/O and parsing run on Tokio's blocking pool (`spawn_blocking`) guarded by a Semaphore.
/// - Session transcripts use typed, incremental byte-offset `IncrementalSessionState` caching.
/// - Concurrent identical parse requests are coalesced (in-flight deduplication).
/// - Active SSE session subscribers share one deduplicated watcher task per transcript.
pub struct AgentCoreService {
    registry: Arc<AgentRegistry>,
    desktop_manifest_json: String,
    desktop_manifest_value: Value,
    desktop_manifest_etag: String,
    alias_map: HashMap<String, String>,
    parse_semaphore: Arc<Semaphore>,
    max_concurrency: usize,
    cache: Arc<Mutex<BoundedParseCache>>,
    session_states: Arc<Mutex<BoundedSessionStateCache>>,
    session_watchers: Arc<Mutex<HashMap<SessionWatchKey, broadcast::Sender<SessionWatchBroadcast>>>>,
    in_flight: Arc<Mutex<HashMap<String, broadcast::Sender<Result<Arc<Value>, String>>>>>,
    decoders: Arc<Mutex<HashMap<String, ManagedStreamDecoder>>>,
    cwd_scanners: Arc<Mutex<HashMap<String, ManagedCwdScanner>>>,
    session_store: Arc<AgentSessionStore>,
    history_index_cache: Arc<Mutex<Option<(Instant, Vec<adeck_agent_core::project_catalog::DiscoveredCliSession>)>>>,
    side_chat_cancels: crate::side_chat_api::SideChatCancelMap,
}

impl AgentCoreService {
    pub fn new() -> anyhow::Result<Self> {
        let registry = Arc::new(AgentRegistry::load_embedded()?);
        let desktop_manifest_json = registry.manifest().export_desktop_manifest_json();
        let desktop_manifest_value: Value = serde_json::from_str(&desktop_manifest_json)?;
        let desktop_manifest_etag = format!(
            "manifest-{:x}",
            stable_fnv1a64(desktop_manifest_json.as_bytes())
        );

        let mut alias_map = HashMap::new();
        for desc in &registry.manifest().agents {
            let canonical = desc.canonical_desktop_id().to_string();
            alias_map.insert(desc.id.to_ascii_lowercase(), canonical.clone());
            alias_map.insert(canonical.to_ascii_lowercase(), canonical.clone());
            for alias in &desc.aliases {
                alias_map.insert(alias.to_ascii_lowercase(), canonical.clone());
            }
            for bin in &desc.binaries {
                alias_map.insert(bin.to_ascii_lowercase(), canonical.clone());
            }
        }

        let max_concurrency = std::thread::available_parallelism()
            .map(|n| n.get().clamp(4, 12))
            .unwrap_or(6);

        let cache = Arc::new(Mutex::new(BoundedParseCache::new(MAX_CACHE_ENTRIES)));
        let session_states = Arc::new(Mutex::new(BoundedSessionStateCache::new(
            MAX_SESSION_STATES,
        )));
        let session_watchers: Arc<
            Mutex<HashMap<SessionWatchKey, broadcast::Sender<SessionWatchBroadcast>>>,
        > = Arc::new(Mutex::new(HashMap::new()));
        let decoders: Arc<Mutex<HashMap<String, ManagedStreamDecoder>>> =
            Arc::new(Mutex::new(HashMap::new()));
        let cwd_scanners: Arc<Mutex<HashMap<String, ManagedCwdScanner>>> =
            Arc::new(Mutex::new(HashMap::new()));
        let history_index_cache: Arc<
            Mutex<
                Option<(
                    Instant,
                    Vec<adeck_agent_core::project_catalog::DiscoveredCliSession>,
                )>,
            >,
        > = Arc::new(Mutex::new(None));

        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            let cache_w = Arc::downgrade(&cache);
            let states_w = Arc::downgrade(&session_states);
            let watchers_w = Arc::downgrade(&session_watchers);
            let decoders_w = Arc::downgrade(&decoders);
            let scanners_w = Arc::downgrade(&cwd_scanners);
            let history_w = Arc::downgrade(&history_index_cache);
            handle.spawn(async move {
                let mut ticker = tokio::time::interval(CACHE_SWEEP_INTERVAL);
                ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                ticker.tick().await;
                loop {
                    ticker.tick().await;
                    let (Some(cache), Some(states), Some(watchers), Some(decoders), Some(scanners), Some(history)) = (
                        cache_w.upgrade(),
                        states_w.upgrade(),
                        watchers_w.upgrade(),
                        decoders_w.upgrade(),
                        scanners_w.upgrade(),
                        history_w.upgrade(),
                    ) else {
                        break;
                    };
                    let now = Instant::now();
                    cache.lock().await.evict_expired(now);
                    let active_watch_keys: HashSet<(String, String)> = {
                        let mut w = watchers.lock().await;
                        w.retain(|_, tx: &mut broadcast::Sender<SessionWatchBroadcast>| tx.receiver_count() > 0);
                        w.keys().map(|(a, p, _)| (a.clone(), p.clone())).collect()
                    };
                    states.lock().await.evict_expired(now, &active_watch_keys);
                    decoders
                        .lock()
                        .await
                        .retain(|_, entry: &mut ManagedStreamDecoder| {
                            now.duration_since(entry.last_used) < STREAM_IDLE_TTL
                        });
                    scanners
                        .lock()
                        .await
                        .retain(|_, entry: &mut ManagedCwdScanner| {
                            now.duration_since(entry.last_used) < STREAM_IDLE_TTL
                        });
                    {
                        let mut h = history.lock().await;
                        if h.as_ref().is_some_and(|(ts, _): &(Instant, Vec<adeck_agent_core::project_catalog::DiscoveredCliSession>)| {
                            now.duration_since(*ts) >= HISTORY_INDEX_RETAIN_TTL
                        }) {
                            *h = None;
                        }
                    }
                }
            });
        }

        Ok(Self {
            registry,
            desktop_manifest_json,
            desktop_manifest_value,
            desktop_manifest_etag,
            alias_map,
            parse_semaphore: Arc::new(Semaphore::new(max_concurrency)),
            max_concurrency,
            cache,
            session_states,
            session_watchers,
            in_flight: Arc::new(Mutex::new(HashMap::new())),
            decoders,
            cwd_scanners,
            session_store: Arc::new(AgentSessionStore::new()),
            history_index_cache,
            side_chat_cancels: Arc::new(Mutex::new(HashMap::new())),
        })
    }

    pub(crate) fn side_chat_cancels(&self) -> crate::side_chat_api::SideChatCancelMap {
        Arc::clone(&self.side_chat_cancels)
    }

    pub fn registry(&self) -> Arc<AgentRegistry> {
        Arc::clone(&self.registry)
    }

    pub fn session_store(&self) -> Arc<AgentSessionStore> {
        Arc::clone(&self.session_store)
    }

    /// Discovers lightweight metadata for all local CLI Agent sessions across all
    /// directories on this machine (zero turns/messages/diffs/tools), cached with
    /// a short TTL and supporting conditional `known_signature` revalidation so
    /// mobile clients can sync the full directory-grouped history index cheaply.
    ///
    /// Bot execution records matching `exclusion` (Bot `coordinator_cli_session_id`
    /// / dispatch `cli_session_id`, AdeckDaemon-managed `bot`/`runtime-homes`/
    pub(crate) async fn cached_local_cli_sessions(
        &self,
        home_dir: PathBuf,
    ) -> Result<Vec<adeck_agent_core::project_catalog::DiscoveredCliSession>, ApiError> {
        let now = Instant::now();
        let cached = {
            let guard = self.history_index_cache.lock().await;
            guard.as_ref().and_then(|(ts, items)| {
                if now.duration_since(*ts) < HISTORY_INDEX_CACHE_TTL {
                    Some(items.clone())
                } else {
                    None
                }
            })
        };
        if let Some(items) = cached {
            return Ok(items);
        }
        let store = Arc::clone(&self.session_store);
        let scanned = self
            .run_blocking_bounded(move || {
                adeck_agent_core::project_catalog::scan_local_cli_sessions(&home_dir, &store)
            })
            .await?;
        let mut guard = self.history_index_cache.lock().await;
        *guard = Some((Instant::now(), scanned.clone()));
        Ok(scanned)
    }

    /// `worktrees` workspaces, or Coordinator prompt titles) are filtered out so
    /// they never pollute interactive Agent History Sessions.
    pub(crate) async fn load_local_history_index(
        &self,
        req: LocalHistoryIndexRequest,
        home_dir: PathBuf,
        exclusion: &BotExecutionExclusionFilter,
    ) -> Result<Value, ApiError> {
        let now = Instant::now();
        let cached = {
            let guard = self.history_index_cache.lock().await;
            guard.as_ref().and_then(|(ts, items)| {
                if now.duration_since(*ts) < HISTORY_INDEX_CACHE_TTL {
                    Some(items.clone())
                } else {
                    None
                }
            })
        };

        let sessions = if let Some(items) = cached {
            items
        } else {
            let store = Arc::clone(&self.session_store);
            let scanned = self
                .run_blocking_bounded(move || {
                    adeck_agent_core::project_catalog::scan_local_cli_sessions(&home_dir, &store)
                })
                .await?;
            let mut guard = self.history_index_cache.lock().await;
            *guard = Some((Instant::now(), scanned.clone()));
            scanned
        };

        let max_total = req
            .max_total
            .unwrap_or(DEFAULT_HISTORY_INDEX_MAX_TOTAL)
            .clamp(1, HARD_HISTORY_INDEX_MAX_TOTAL);
        let limit_per_dir = req.limit_per_dir.filter(|&n| n > 0);

        let filtered_sessions: Vec<&_> = sessions
            .iter()
            .filter(|sess| {
                !sess.workspace_path.is_empty()
                    && !sess.session_id.is_empty()
                    && !sess.is_bot_coordinator
                    && !exclusion.matches(
                        &sess.session_id,
                        &sess.workspace_path,
                        &sess.transcript_path,
                        &sess.title,
                    )
            })
            .collect();

        let mut selected = Vec::with_capacity(filtered_sessions.len().min(max_total));
        let mut counts_by_dir: HashMap<String, usize> = HashMap::new();
        let mut truncated = false;

        for sess in &filtered_sessions {
            if let Some(per_dir) = limit_per_dir {
                let count = counts_by_dir.entry(sess.canonical_key.clone()).or_insert(0);
                if *count >= per_dir {
                    truncated = true;
                    continue;
                }
                *count += 1;
            }
            if selected.len() >= max_total {
                truncated = true;
                break;
            }
            selected.push(*sess);
        }

        let total = filtered_sessions.len();
        let mut sig_buf = String::with_capacity(selected.len().saturating_mul(48));
        for sess in &selected {
            sig_buf.push_str(&sess.provider);
            sig_buf.push('|');
            sig_buf.push_str(&sess.session_id);
            sig_buf.push('|');
            sig_buf.push_str(&sess.last_modified_secs.to_string());
            sig_buf.push('|');
            sig_buf.push_str(&sess.workspace_path);
            sig_buf.push('|');
            sig_buf.push_str(&sess.title);
            sig_buf.push('\n');
        }
        let signature = (stable_fnv1a64(sig_buf.as_bytes()) & 0x7FFF_FFFF_FFFF_FFFF) as i64;

        if req.known_signature == Some(signature) {
            return Ok(json!({
                "unchanged": true,
                "signature": signature,
                "total": total,
                "truncated": truncated,
            }));
        }

        let mut items = Vec::with_capacity(selected.len());
        for sess in selected {
            let (display_name, supports_resume) = self.history_provider_metadata(&sess.provider);
            let title = truncate_chars(sess.title.trim(), MAX_HISTORY_TITLE_CHARS);
            items.push(json!({
                "session_id": sess.session_id,
                "source": sess.provider,
                "display_name": display_name,
                "title": title,
                "cwd": sess.workspace_path,
                "last_modified_secs": sess.last_modified_secs,
                "transcript_path": sess.transcript_path,
                "supports_resume": supports_resume,
            }));
        }

        Ok(json!({
            "unchanged": false,
            "signature": signature,
            "total": total,
            "truncated": truncated,
            "items": items,
        }))
    }

    fn history_provider_metadata(&self, provider: &str) -> (String, bool) {
        let canonical = transcript_paths::canonical_transcript_provider(provider);
        if let Some(desc) = self.registry.manifest().agents.iter().find(|d| {
            d.id.eq_ignore_ascii_case(&canonical)
                || d.canonical_desktop_id().eq_ignore_ascii_case(&canonical)
                || d.aliases.iter().any(|a| a.eq_ignore_ascii_case(&canonical))
        }) {
            return (desc.display_name.clone(), desc.capabilities.resume);
        }
        let fallback_name = match canonical.as_str() {
            "claude" => "Claude Code",
            "codex" => "Codex",
            "traecli" => "Trae",
            "cursor" => "Cursor",
            "agy" => "Antigravity",
            "gemini" => "Gemini",
            "opencode" => "OpenCode",
            other => other,
        };
        let fallback_resume = matches!(
            canonical.as_str(),
            "claude" | "codex" | "traecli" | "cursor" | "agy" | "opencode"
        );
        (fallback_name.to_string(), fallback_resume)
    }

    /// Resolves and builds a paginated `RemoteAgentExecutionDetail` JSON payload for a
    /// local CLI Agent session directly inside `adeck-daemon` (never bouncing to `Adeck.app`).
    ///
    /// Resolution priority:
    /// 1. Explicit local `transcript_path` on the mounted snapshot (if present on disk).
    /// 2. Explicit `provider_session_id` on the mounted snapshot -> `locate_underlying_cli_transcript`.
    /// 3. Live local `agent_pid` / `foreground_pid` argv inspection (`KERN_PROCARGS2` / `/proc/<pid>/cmdline`)
    ///    via `launch_flags::extract` (`--resume <id>` -> direct path; explicit `--continue` -> latest in `cwd`).
    /// 4. Non-synthetic `session_id` lookup (for historical / direct provider session IDs).
    /// 5. Safe fallback to live snapshot tail messages (zero heuristic guessing for fresh sessions).
    pub(crate) async fn load_local_agent_detail(
        &self,
        req: LocalAgentDetailRequest,
        mounted_agent: Option<Value>,
        snapshot_revision: u64,
        data_dir: PathBuf,
        home_dir: PathBuf,
    ) -> Result<Value, ApiError> {
        let effective_source = mounted_agent
            .as_ref()
            .and_then(|a| a.get("source").and_then(Value::as_str))
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
            .or_else(|| req.source.clone().filter(|s| !s.is_empty()));

        let effective_cwd = mounted_agent
            .as_ref()
            .and_then(|a| a.get("cwd").and_then(Value::as_str))
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
            .or_else(|| req.cwd.clone().filter(|s| !s.is_empty()));

        let conversation_cleared = mounted_agent
            .as_ref()
            .and_then(|a| a.get("conversation_cleared").and_then(Value::as_bool))
            .unwrap_or(false);

        let explicit_provider_sid = mounted_agent
            .as_ref()
            .and_then(|a| {
                a.get("provider_session_id")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty() && !is_synthetic_session_id(s))
                    .or_else(|| {
                        a.get("hook_session_id")
                            .and_then(Value::as_str)
                            .filter(|s| !s.is_empty() && !is_synthetic_session_id(s))
                    })
            })
            .map(ToString::to_string);

        let mounted_transcript = mounted_agent
            .as_ref()
            .and_then(|a| a.get("transcript_path").and_then(Value::as_str))
            .filter(|s| !s.is_empty())
            .map(ToString::to_string);

        let explicit_transcript = mounted_transcript.clone().or_else(|| {
            // Never let a stale client-supplied `transcript_path` from an older
            // snapshot leak old turns after a live session was cleared via `/clear`
            // or already switched to a brand-new `provider_session_id`.
            if mounted_agent.is_some()
                && (conversation_cleared || explicit_provider_sid.is_some())
            {
                return None;
            }
            req.transcript_path
                .as_deref()
                .filter(|tp| is_safe_requested_transcript_path(tp, &home_dir, &data_dir))
                .map(ToString::to_string)
        });

        let mut live_pids: Vec<u32> = Vec::new();
        if let Some(ref agent) = mounted_agent {
            for key in ["agent_pid", "foreground_pid"] {
                if let Some(pid) = agent.get(key).and_then(Value::as_u64)
                    && pid > 0
                    && let Ok(pid32) = u32::try_from(pid)
                    && !live_pids.contains(&pid32)
                {
                    live_pids.push(pid32);
                }
            }
        }

        let is_live_running = mounted_agent
            .as_ref()
            .and_then(|a| a.get("status").and_then(Value::as_str))
            .is_some_and(|s| !s.eq_ignore_ascii_case("idle"));

        let live_tail = mounted_agent
            .as_ref()
            .map(extract_live_tail_from_mounted_agent)
            .unwrap_or_default();

        let skip_cleared_resolution =
            conversation_cleared && mounted_transcript.is_none() && explicit_provider_sid.is_none();

        let resolved = if skip_cleared_resolution {
            None
        } else {
            let store = Arc::clone(&self.session_store);
            let req_session_id = req.session_id.clone();
            let source_for_resolve = effective_source.clone();
            let cwd_for_resolve = effective_cwd.clone();
            self.run_blocking_bounded(move || {
                resolve_local_agent_transcript_path(
                    &req_session_id,
                    source_for_resolve.as_deref(),
                    cwd_for_resolve.as_deref(),
                    explicit_transcript.as_deref(),
                    explicit_provider_sid.as_deref(),
                    &live_pids,
                    &data_dir,
                    &home_dir,
                    &store,
                )
            })
            .await?
        };

        let max_turns_cap = if req.is_encrypted_device_rpc { 100 } else { 50 };
        let max_payload_bytes = if req.is_encrypted_device_rpc {
            ENCRYPTED_CHANNEL_MAX_PAYLOAD_BYTES
        } else {
            DEFAULT_LEGACY_MAX_PAYLOAD_BYTES
        };
        let max_turns = req.max_turns.unwrap_or(30).clamp(1, max_turns_cap);

        if let Some((canonical_agent, transcript_path)) = resolved {
            let state_arc = self.get_session_state(&canonical_agent, &transcript_path).await;
            let registry = Arc::clone(&self.registry);
            let session_id = req.session_id;
            let before_turn_index = req.before_turn_index;
            let payload = self
                .run_blocking_bounded(move || {
                    let mut st = state_arc.blocking_lock();
                    st.advance_from_disk();
                    let messages = st.ensure_messages(&registry);
                    let tools = st.ensure_tools().to_vec();
                    let diffs = st.ensure_diffs();
                    let usage = st.ensure_usage(&registry);
                    let checklist = st.ensure_checklist();
                    let resolved_cwd = effective_cwd.or_else(|| st.ensure_cwd());
                    session_detail::build_agent_detail_json(&AgentDetailBuildParams {
                        session_id: &session_id,
                        working_directory: resolved_cwd.as_deref(),
                        messages: &messages,
                        tools: &tools,
                        diffs: &diffs,
                        token_usage: usage.as_ref(),
                        checklist: checklist.as_ref(),
                        live_tail: &live_tail,
                        is_live_running,
                        max_turns,
                        before_turn_index,
                        max_payload_bytes,
                        snapshot_revision,
                    })
                })
                .await?;
            return Ok(payload);
        }

        Ok(session_detail::build_agent_detail_json(
            &AgentDetailBuildParams {
                session_id: &req.session_id,
                working_directory: effective_cwd.as_deref(),
                messages: &[],
                tools: &[],
                diffs: &[],
                token_usage: None,
                checklist: None,
                live_tail: &live_tail,
                is_live_running,
                max_turns,
                before_turn_index: req.before_turn_index,
                max_payload_bytes,
                snapshot_revision,
            },
        ))
    }

    pub(crate) async fn snapshot_session_transcript(
        &self,
        canonical_agent: &str,
        path: &str,
    ) -> Result<TranscriptSnapshot, ApiError> {
        let state_arc = self.get_session_state(canonical_agent, path).await;
        let registry = Arc::clone(&self.registry);
        self.run_blocking_bounded(move || {
            let mut st = state_arc.blocking_lock();
            st.advance_from_disk();
            let messages = st.ensure_messages(&registry);
            let tools = st.ensure_tools().to_vec();
            let diffs = st.ensure_diffs();
            let checklist = st.ensure_checklist();
            TranscriptSnapshot {
                messages: messages.to_vec(),
                tools,
                diffs: diffs.to_vec(),
                checklist,
            }
        })
        .await
    }

    async fn get_session_state(
        &self,
        canonical_agent: &str,
        path: &str,
    ) -> Arc<Mutex<IncrementalSessionState>> {
        self.session_states
            .lock()
            .await
            .get_or_create(canonical_agent, path)
    }

    /// Runs a blocking parse closure guarded by the bounded semaphore.
    async fn run_blocking_bounded<T, F>(&self, work: F) -> Result<T, ApiError>
    where
        T: Send + 'static,
        F: FnOnce() -> T + Send + 'static,
    {
        let _permit = self
            .parse_semaphore
            .clone()
            .acquire_owned()
            .await
            .map_err(|e| ApiError::internal(format!("parse semaphore closed: {e}")))?;
        tokio::task::spawn_blocking(work)
            .await
            .map_err(|e| ApiError::internal(format!("blocking parse task failed: {e}")))
    }

    /// Cached + in-flight-coalesced blocking parse returning an `Arc<Value>`.
    async fn cached_parse<F>(&self, cache_key: String, work: F) -> Result<Arc<Value>, ApiError>
    where
        F: FnOnce() -> Result<Value, String> + Send + 'static,
    {
        if let Some(hit) = self.cache.lock().await.get(&cache_key) {
            return Ok(hit);
        }

        // Check if an identical parse is already in flight; coalesce if so.
        let mut rx_opt = None;
        let tx = {
            let mut inflight = self.in_flight.lock().await;
            if let Some(existing_tx) = inflight.get(&cache_key) {
                rx_opt = Some(existing_tx.subscribe());
                None
            } else {
                let (tx, _) = broadcast::channel(8);
                inflight.insert(cache_key.clone(), tx.clone());
                Some(tx)
            }
        };

        if let Some(mut rx) = rx_opt {
            return match rx.recv().await {
                Ok(Ok(val)) => Ok(val),
                Ok(Err(msg)) => Err(ApiError::internal(msg)),
                Err(_) => {
                    // Fallback if sender dropped before broadcasting.
                    if let Some(hit) = self.cache.lock().await.get(&cache_key) {
                        Ok(hit)
                    } else {
                        Err(ApiError::internal("coalesced parse interrupted"))
                    }
                }
            };
        }

        let tx = tx.expect("leader must hold broadcast sender");
        let sem = Arc::clone(&self.parse_semaphore);
        let cache = Arc::clone(&self.cache);
        let inflight = Arc::clone(&self.in_flight);
        let key_clone = cache_key.clone();

        let result: Result<Arc<Value>, String> = async {
            let _permit = sem
                .acquire_owned()
                .await
                .map_err(|e| format!("parse semaphore closed: {e}"))?;
            let raw = tokio::task::spawn_blocking(work)
                .await
                .map_err(|e| format!("blocking parse panicked: {e}"))??;
            let arc = Arc::new(raw);
            cache.lock().await.insert(key_clone.clone(), Arc::clone(&arc));
            Ok(arc)
        }
        .await;

        inflight.lock().await.remove(&cache_key);
        let _ = tx.send(result.clone());

        result.map_err(ApiError::internal)
    }

    async fn evict_stale_decoders(&self) {
        let mut map = self.decoders.lock().await;
        let now = Instant::now();
        map.retain(|_, entry| now.duration_since(entry.last_used) < STREAM_IDLE_TTL);
        while map.len() >= MAX_ACTIVE_DECODERS {
            if let Some(oldest_key) = map
                .iter()
                .min_by_key(|(_, v)| v.last_used)
                .map(|(k, _)| k.clone())
            {
                map.remove(&oldest_key);
            } else {
                break;
            }
        }
    }

    async fn evict_stale_cwd_scanners(&self) {
        let mut map = self.cwd_scanners.lock().await;
        let now = Instant::now();
        map.retain(|_, entry| now.duration_since(entry.last_used) < STREAM_IDLE_TTL);
        while map.len() >= MAX_ACTIVE_CWD_SCANNERS {
            if let Some(oldest_key) = map
                .iter()
                .min_by_key(|(_, v)| v.last_used)
                .map(|(k, _)| k.clone())
            {
                map.remove(&oldest_key);
            } else {
                break;
            }
        }
    }
}

/// Mounts all `/v1/agent-core/*` endpoints onto the AdeckDaemon router.
pub fn router(ctx: AppContext) -> Router {
    Router::new()
        .route("/v1/agent-core/manifest", get(get_manifest))
        .route("/v1/agent-core/canonical-id", get(get_canonical_id))
        .route("/v1/agent-core/capabilities/{id}", get(get_capabilities))
        .route("/v1/agent-core/session/query", post(query_session))
        .route("/v1/agent-core/session/tool-output", post(fetch_tool_output))
        .route("/v1/agent-core/session/stream", get(stream_session_updates))
        .route("/v1/agent-core/checklist/reduce", post(reduce_checklist))
        .route("/v1/agent-core/sessions/batch", post(batch_query_sessions))
        .route("/v1/agent-core/sessions/delete", post(delete_sessions))
        .route(
            "/v1/agent-core/sessions/scan-rollouts",
            post(scan_rollout_sessions),
        )
        .route("/v1/agent-core/cursor-store/query", post(query_cursor_store))
        .route("/v1/agent-core/subagents/query", post(query_subagent))
        .route("/v1/agent-core/subagents/batch", post(batch_query_subagents))
        .route("/v1/agent-core/signals/parse", post(parse_signals))
        .route(
            "/v1/agent-core/signals/codex-rate-limits",
            post(query_codex_rate_limits),
        )
        .route("/v1/agent-core/model-catalog", post(query_model_catalog))
        .route(
            "/v1/agent-core/launch-flags/extract",
            post(extract_launch_flags),
        )
        .route(
            "/v1/agent-core/launch-flags/merge-permission",
            post(merge_permission_mode),
        )
        .route(
            "/v1/agent-core/launch-flags/deduplicate",
            post(deduplicate_launch_flags),
        )
        .route("/v1/agent-core/diff/unified", post(compute_unified_diff))
        .route("/v1/agent-core/diff/apply-patch", post(parse_apply_patch))
        .route(
            "/v1/agent-core/diff/contribution",
            post(load_contribution_diffs),
        )
        .route(
            "/v1/agent-core/transcript/locate",
            post(locate_transcript_path),
        )
        .route("/v1/agent-core/cwd/scan", post(scan_cwd))
        .route("/v1/agent-core/cwd/scan-batch", post(scan_cwd_batch))
        .route("/v1/agent-core/cwd/scanners", post(create_cwd_scanner))
        .route(
            "/v1/agent-core/cwd/scanners/{id}/consume",
            post(consume_cwd_scanner),
        )
        .route(
            "/v1/agent-core/cwd/scanners/{id}",
            delete(delete_cwd_scanner),
        )
        .route("/v1/agent-core/stream/decode", post(decode_stream_batch))
        .route(
            "/v1/agent-core/stream/decoders",
            post(create_stream_decoder),
        )
        .route(
            "/v1/agent-core/stream/decoders/{id}/lines",
            post(push_stream_decoder_lines),
        )
        .route(
            "/v1/agent-core/stream/decoders/{id}/finish",
            post(finish_stream_decoder),
        )
        .route(
            "/v1/agent-core/stream/decoders/{id}",
            delete(delete_stream_decoder),
        )
        .route("/v1/agent-core/store/title", post(store_resolve_title))
        .route(
            "/v1/agent-core/store/codex/thread-names",
            post(store_codex_thread_names),
        )
        .route(
            "/v1/agent-core/store/thread-titles",
            post(store_thread_titles),
        )
        .route(
            "/v1/agent-core/store/antigravity/summaries",
            post(store_antigravity_summaries),
        )
        .route(
            "/v1/agent-core/store/antigravity/db-path",
            post(store_antigravity_db_path),
        )
        .route(
            "/v1/agent-core/store/paths",
            get(store_canonical_paths).post(store_canonical_paths),
        )
        .route(
            "/v1/agent-core/store/antigravity/steps",
            post(store_antigravity_steps),
        )
        .route("/v1/agent-core/store/codex/state", post(store_codex_state))
        .route(
            "/v1/agent-core/store/opencode/sessions",
            post(store_opencode_sessions),
        )
        .route(
            "/v1/agent-core/store/opencode/has-parts",
            post(store_opencode_has_parts),
        )
        .route(
            "/v1/agent-core/store/opencode/active-lookup",
            post(store_opencode_active_lookup),
        )
        .route(
            "/v1/agent-core/store/watch-roots",
            get(store_watch_roots).post(store_watch_roots),
        )
        .route(
            "/v1/agent-core/usage/bot-sessions",
            get(usage_bot_sessions).post(usage_bot_sessions_post),
        )
        .route("/v1/agent-core/sessions/catalog", post(query_sessions_catalog))
        .route(
            "/v1/agent-core/remote/scan-script",
            get(get_remote_scan_script).post(get_remote_scan_script),
        )
        .route("/v1/agent-core/turn/completion", post(query_turn_completion))
        .route(
            "/v1/agent-core/turn/codex-latest",
            post(query_codex_latest_turn_event),
        )
        .route(
            "/v1/agent-core/turn/claude-subagent-state",
            post(query_claude_subagent_disk_state),
        )
        .route(
            "/v1/agent-core/transcript/tail-scan",
            post(scan_transcript_tail),
        )
        .route(
            "/v1/agent-core/transcript/tail-stream",
            get(stream_transcript_tail),
        )
        .route(
            "/v1/agent-core/side-chat/ask",
            post(crate::side_chat_api::ask_side_chat),
        )
        .route(
            "/v1/agent-core/side-chat/cancel",
            post(crate::side_chat_api::cancel_side_chat),
        )
        .with_state(ctx)
}

// MARK: - Manifest & Canonical Identity

#[derive(Deserialize)]
struct ManifestQuery {
    #[serde(default)]
    format: Option<String>,
}

async fn get_manifest(
    State(ctx): State<AppContext>,
    headers: HeaderMap,
    Query(q): Query<ManifestQuery>,
) -> Response {
    let svc = &ctx.agent_core;
    if let Some(inm) = headers
        .get("if-none-match")
        .and_then(|v| v.to_str().ok())
        .map(|s| s.trim().trim_matches('"'))
        && inm == svc.desktop_manifest_etag
    {
        return StatusCode::NOT_MODIFIED.into_response();
    }

    let body = if q.format.as_deref() == Some("raw_desktop") {
        json!({
            "ok": true,
            "etag": svc.desktop_manifest_etag,
            "desktop_manifest_json": svc.desktop_manifest_json,
            "aliases": svc.alias_map,
        })
    } else {
        json!({
            "ok": true,
            "etag": svc.desktop_manifest_etag,
            "desktop_manifest": svc.desktop_manifest_value,
            "desktop_manifest_json": svc.desktop_manifest_json,
            "aliases": svc.alias_map,
        })
    };

    let mut resp = Json(body).into_response();
    if let Ok(val) = HeaderValue::from_str(&svc.desktop_manifest_etag) {
        resp.headers_mut().insert("etag", val);
    }
    resp
}

#[derive(Deserialize)]
struct CanonicalIdQuery {
    id: String,
}

async fn get_canonical_id(
    State(ctx): State<AppContext>,
    Query(q): Query<CanonicalIdQuery>,
) -> Json<Value> {
    let canonical = ctx.agent_core.registry.canonical_desktop_id(&q.id);
    Json(json!({
        "ok": true,
        "canonical_id": canonical,
    }))
}

async fn get_capabilities(
    State(ctx): State<AppContext>,
    AxumPath(id): AxumPath<String>,
) -> Result<Json<Value>, ApiError> {
    let Some(driver) = ctx.agent_core.registry.driver(&id) else {
        return Err(ApiError::not_found(format!("unknown agent id: {id}")));
    };
    Ok(Json(json!({
        "ok": true,
        "agent_id": driver.id(),
        "capabilities": driver.capabilities(),
    })))
}

// MARK: - Unified Minimal-Payload Session Query & Batch Query

#[derive(Debug, Clone, Deserialize)]
struct SessionQueryRequest {
    agent_id: String,
    path: String,
    /// Requested sections: `title`, `usage`, `usage_turns`, `signals`, `tools`, `diffs`, `messages`, `cwd`.
    #[serde(default)]
    fields: Vec<String>,
    #[serde(default)]
    if_none_match: Option<String>,
    /// Optional monotonic revision cursor from a prior response. When the file
    /// has only appended since `after_revision`, returns only added/updated
    /// `tools` and `diffs` with `is_delta: true`.
    #[serde(default)]
    after_revision: Option<u64>,
    #[serde(default)]
    fallback_epoch_secs: Option<f64>,
    #[serde(default)]
    limit: Option<usize>,
    #[serde(default)]
    offset: Option<usize>,
    #[serde(default)]
    tail: Option<usize>,
    #[serde(default)]
    since_secs: Option<f64>,
    #[serde(default)]
    include_tool_output: Option<bool>,
    #[serde(default)]
    max_patch_bytes: Option<usize>,
}

/// Wire projection of `ToolUseRecord` that preserves `has_output` even when
/// `include_tool_output: false` omits the bulky `output` payload.
#[derive(Debug, Clone, Serialize)]
struct ToolUseWireItem {
    id: String,
    name: String,
    input: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    output: Option<String>,
    has_output: bool,
    status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    turn_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    timestamp_secs: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    checklist_meta: Option<ChecklistToolMeta>,
}

impl ToolUseWireItem {
    fn from_record(rec: &ToolUseRecord, include_output: bool) -> Self {
        let has_output = rec.output.as_ref().is_some_and(|s| !s.is_empty());
        let checklist_meta = checklist::summarize_checklist_tool(&rec.name, &rec.input);
        Self {
            id: rec.id.clone(),
            name: rec.name.clone(),
            input: rec.input.clone(),
            output: if include_output {
                rec.output.clone()
            } else {
                None
            },
            has_output,
            status: rec.status.clone(),
            turn_id: rec.turn_id.clone(),
            timestamp_secs: rec.timestamp_secs,
            checklist_meta,
        }
    }
}

fn project_diffs(
    items: Vec<CodeDiffRecord>,
    since_secs: Option<f64>,
    offset: Option<usize>,
    limit: Option<usize>,
    tail: Option<usize>,
    max_patch_bytes: Option<usize>,
) -> (Vec<CodeDiffRecord>, usize) {
    let mut filtered = items;
    if let Some(since) = since_secs {
        filtered.retain(|d| d.timestamp_secs.is_none_or(|ts| ts >= since));
    }
    let total = filtered.len();
    let mut sliced = slice_window(filtered, offset, limit, tail);
    if let Some(max_bytes) = max_patch_bytes {
        for item in &mut sliced {
            if item.patch.len() > max_bytes {
                let mut end = max_bytes;
                while end > 0 && !item.patch.is_char_boundary(end) {
                    end -= 1;
                }
                item.patch.truncate(end);
            }
        }
    }
    (sliced, total)
}

#[derive(Debug, Clone, Default, Serialize)]
struct SessionQueryResponse {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    etag: Option<String>,
    not_modified: bool,
    revision: u64,
    byte_offset: u64,
    is_delta: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    title: Option<Option<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    cwd: Option<Option<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    usage: Option<Option<TokenUsage>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    usage_turns: Option<Vec<UsageTurn>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    usage_turns_total: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    signals: Option<Option<TranscriptSignals>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    tools: Option<Vec<ToolUseWireItem>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    tools_total: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    diffs: Option<Vec<CodeDiffRecord>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    diffs_total: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    messages: Option<Vec<TranscriptMessage>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    messages_total: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    turn_timings: Option<Vec<TurnTiming>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    checklist: Option<Option<SessionChecklist>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    checklists: Option<Vec<SessionChecklist>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pending_question: Option<Option<PendingQuestion>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    media_turns: Option<Vec<AgyTranscriptMediaTurn>>,
}

async fn execute_session_query(
    svc: &AgentCoreService,
    req: SessionQueryRequest,
) -> Result<SessionQueryResponse, ApiError> {
    let canonical = svc.registry.canonical_desktop_id(&req.agent_id);
    let path_buf = PathBuf::from(&req.path);
    let quick_fp = FileStatFingerprint::for_path(&path_buf);
    let quick_etag = quick_fp.as_ref().map(FileStatFingerprint::etag);

    if let (Some(req_etag), Some(cur_etag)) = (req.if_none_match.as_deref(), quick_etag.as_deref())
        && req_etag == cur_etag
    {
        let state_arc = svc.get_session_state(&canonical, &req.path).await;
        let state = state_arc.lock().await;
        return Ok(SessionQueryResponse {
            ok: true,
            etag: quick_etag,
            not_modified: true,
            revision: state.revision(),
            byte_offset: state.byte_offset(),
            is_delta: false,
            ..Default::default()
        });
    }

    let fields: HashSet<String> = if req.fields.is_empty() {
        ["title", "usage"].into_iter().map(str::to_string).collect()
    } else {
        req.fields
            .iter()
            .map(|f| f.trim().to_ascii_lowercase())
            .collect()
    };

    let state_arc = svc.get_session_state(&canonical, &req.path).await;
    let reg = Arc::clone(&svc.registry);
    let permit = svc
        .parse_semaphore
        .clone()
        .acquire_owned()
        .await
        .map_err(|e| ApiError::internal(format!("parse semaphore closed: {e}")))?;

    tokio::task::spawn_blocking(move || {
        let _permit = permit;
        let mut state = state_arc.blocking_lock();
        let _outcome = state.advance_from_disk();

        let revision = state.revision();
        let byte_offset = state.byte_offset();
        let etag = state.etag();

        if let Some(after_rev) = req.after_revision
            && after_rev == revision
            && state.can_serve_delta(after_rev)
        {
            return SessionQueryResponse {
                ok: true,
                etag,
                not_modified: true,
                revision,
                byte_offset,
                is_delta: false,
                ..Default::default()
            };
        }

        let use_delta = req
            .after_revision
            .is_some_and(|after_rev| state.can_serve_delta(after_rev) && after_rev < revision);
        let after_rev = req.after_revision.unwrap_or(0);
        let include_output = req.include_tool_output.unwrap_or(true);

        let mut resp = SessionQueryResponse {
            ok: true,
            etag,
            not_modified: false,
            revision,
            byte_offset,
            is_delta: use_delta,
            ..Default::default()
        };

        if fields.contains("title") {
            resp.title = Some(state.ensure_title());
        }

        if fields.contains("cwd") {
            resp.cwd = Some(state.ensure_cwd());
        }

        if fields.contains("usage") {
            resp.usage = Some(state.ensure_usage(&reg));
        }

        if fields.contains("usage_turns") {
            let fallback = req.fallback_epoch_secs.unwrap_or(0.0);
            let cached = state.ensure_usage_turns(&reg, fallback);
            let mut turns = (*cached).clone();
            if let Some(since) = req.since_secs {
                turns.retain(|t| t.timestamp_secs >= since);
            }
            let total = turns.len();
            let sliced = slice_window(turns, req.offset, req.limit, req.tail);
            resp.usage_turns_total = Some(total);
            resp.usage_turns = Some(sliced);
        }

        if fields.contains("signals") {
            resp.signals = Some(state.ensure_signals());
        }

        if fields.contains("tools") {
            if use_delta {
                let (changed, total) = state.tools_since(after_rev);
                let projected: Vec<ToolUseWireItem> = changed
                    .into_iter()
                    .filter(|t| {
                        req.since_secs
                            .is_none_or(|since| t.timestamp_secs.is_none_or(|ts| ts >= since))
                    })
                    .map(|t| ToolUseWireItem::from_record(t, include_output))
                    .collect();
                resp.tools_total = Some(total);
                resp.tools = Some(projected);
            } else {
                let all = state.ensure_tools();
                let mut filtered: Vec<ToolUseWireItem> = all
                    .iter()
                    .filter(|t| {
                        req.since_secs
                            .is_none_or(|since| t.timestamp_secs.is_none_or(|ts| ts >= since))
                    })
                    .map(|t| ToolUseWireItem::from_record(t, include_output))
                    .collect();
                let total = filtered.len();
                filtered = slice_window(filtered, req.offset, req.limit, req.tail);
                resp.tools_total = Some(total);
                resp.tools = Some(filtered);
            }
        }

        if fields.contains("diffs") {
            if use_delta {
                let (changed, total) = state.diffs_since(after_rev);
                let (projected, _) = project_diffs(
                    changed,
                    req.since_secs,
                    None,
                    None,
                    None,
                    req.max_patch_bytes,
                );
                resp.diffs_total = Some(total);
                resp.diffs = Some(projected);
            } else {
                let all = state.ensure_diffs();
                let (projected, total) = project_diffs(
                    (*all).clone(),
                    req.since_secs,
                    req.offset,
                    req.limit,
                    req.tail,
                    req.max_patch_bytes,
                );
                resp.diffs_total = Some(total);
                resp.diffs = Some(projected);
            }
        }

        if fields.contains("messages") {
            let cached = state.ensure_messages(&reg);
            let mut items = (*cached).clone();
            if let Some(since) = req.since_secs {
                items.retain(|m| m.timestamp_secs.is_none_or(|ts| ts >= since));
            }
            let total = items.len();
            let sliced = slice_window(items, req.offset, req.limit, req.tail);
            resp.messages_total = Some(total);
            resp.messages = Some(sliced);
        }

        if fields.contains("turn_timings") {
            let cached = state.ensure_turn_timings(&reg);
            resp.turn_timings = Some((*cached).clone());
        }

        if fields.contains("checklist") {
            let checklists = state.ensure_checklists();
            resp.checklist = Some(checklists.last().cloned());
            resp.checklists = Some(checklists);
        }

        if fields.contains("pending_question") {
            resp.pending_question = Some(state.ensure_pending_question());
        }

        if fields.contains("media_turns") {
            resp.media_turns = Some(transcript_signals::extract_agy_media_turns(&path_buf));
        }

        resp
    })
    .await
    .map_err(|e| ApiError::internal(format!("session query task failed: {e}")))
}

#[derive(Debug, Deserialize)]
struct FetchToolOutputRequest {
    agent_id: String,
    path: String,
    tool_id: String,
}

/// Fetches a single tool's full `output` and `status` in O(1) from the typed
/// `IncrementalSessionState` cache so collapsed tool cards can lazy-load on expand.
async fn fetch_tool_output(
    State(ctx): State<AppContext>,
    Json(req): Json<FetchToolOutputRequest>,
) -> Result<Json<Value>, ApiError> {
    let canonical = ctx.agent_core.registry.canonical_desktop_id(&req.agent_id);
    let state_arc = ctx.agent_core.get_session_state(&canonical, &req.path).await;
    let tool_id = req.tool_id.clone();
    let permit = ctx
        .agent_core
        .parse_semaphore
        .clone()
        .acquire_owned()
        .await
        .map_err(|e| ApiError::internal(format!("parse semaphore closed: {e}")))?;

    let found = tokio::task::spawn_blocking(move || {
        let _permit = permit;
        let mut state = state_arc.blocking_lock();
        state.advance_from_disk();
        state
            .tool_by_id(&tool_id)
            .map(|t| (t.output.clone(), t.status.clone()))
    })
    .await
    .map_err(|e| ApiError::internal(format!("tool output task failed: {e}")))?;

    let (output, status) = match found {
        Some((out, st)) => (out, Some(st)),
        None => (None, None),
    };
    Ok(Json(json!({
        "ok": true,
        "tool_id": req.tool_id,
        "output": output,
        "status": status,
    })))
}

#[derive(Debug, Deserialize)]
struct ReduceChecklistRequest {
    #[serde(default)]
    tools: Vec<ToolUseRecord>,
}

/// Pure reducer endpoint for surfaces (such as Bot coordinator sessions) that
/// hold daemon-emitted tool activities in memory and need the canonical
/// `SessionChecklist` without duplicating checklist parsing outside `adeck-agent-core`.
async fn reduce_checklist(
    Json(req): Json<ReduceChecklistRequest>,
) -> Result<Json<Value>, ApiError> {
    let reduced = checklist::reduce_checklist_from_tools(&req.tools);
    Ok(Json(json!({
        "ok": true,
        "checklist": reduced,
    })))
}

#[derive(Debug, Deserialize)]
struct SessionStreamQuery {
    agent_id: String,
    path: String,
    #[serde(default)]
    subagent_dir: Option<String>,
    #[serde(default)]
    include_tool_output: Option<bool>,
    #[serde(default)]
    max_patch_bytes: Option<usize>,
}

/// Computes a lightweight fingerprint for a subagent directory (dir mtime +
/// entry count + newest child mtime) without reading any child file contents.
fn subagent_dir_fingerprint(dir: &Path) -> Option<(u128, usize, u128)> {
    let meta = std::fs::metadata(dir).ok()?;
    let dir_mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let mut count = 0usize;
    let mut max_child_mtime = 0u128;
    if let Ok(entries) = std::fs::read_dir(dir) {
        for entry in entries.flatten().take(256) {
            count += 1;
            if let Ok(m) = entry.metadata()
                && let Ok(t) = m.modified()
                && let Ok(d) = t.duration_since(UNIX_EPOCH)
            {
                max_child_mtime = max_child_mtime.max(d.as_nanos());
            }
        }
    }
    Some((dir_mtime, count, max_child_mtime))
}

fn project_stream_payload(
    event: &SessionWatchBroadcast,
    include_tool_output: bool,
    max_patch_bytes: Option<usize>,
) -> Value {
    let tools: Vec<ToolUseWireItem> = event
        .tools
        .iter()
        .map(|t| ToolUseWireItem::from_record(t, include_tool_output))
        .collect();
    let (diffs, _) = project_diffs(
        (*event.diffs).clone(),
        None,
        None,
        None,
        None,
        max_patch_bytes,
    );
    json!({
        "ok": true,
        "etag": event.etag,
        "revision": event.revision,
        "byte_offset": event.byte_offset,
        "is_delta": event.is_delta,
        "tools": tools,
        "tools_total": event.tools_total,
        "diffs": diffs,
        "diffs_total": event.diffs_total,
        "usage": event.usage,
        "checklist": event.checklist,
        "checklists": event.checklists,
        "pending_question": event.pending_question,
        "subagents_changed": event.subagents_changed,
    })
}

/// Shared deduplicated SSE stream pushing `session_snapshot` followed by
/// incremental `session_delta` frames whenever the transcript or subagent
/// directory changes on disk. Automatically stops watching when the last
/// subscriber disconnects.
async fn stream_session_updates(
    State(ctx): State<AppContext>,
    Query(q): Query<SessionStreamQuery>,
) -> Result<Sse<impl tokio_stream::Stream<Item = Result<SseEvent, Infallible>>>, ApiError> {
    if q.path.trim().is_empty() {
        return Err(ApiError::bad_request("path is required"));
    }
    let svc = Arc::clone(&ctx.agent_core);
    let canonical = svc.registry.canonical_desktop_id(&q.agent_id);
    let include_tool_output = q.include_tool_output.unwrap_or(false);
    let max_patch_bytes = q.max_patch_bytes;
    let subagent_dir = q
        .subagent_dir
        .filter(|s| !s.trim().is_empty());

    // 1. Build initial snapshot from the shared typed incremental state.
    let state_arc = svc.get_session_state(&canonical, &q.path).await;
    let reg = Arc::clone(&svc.registry);
    let permit = svc
        .parse_semaphore
        .clone()
        .acquire_owned()
        .await
        .map_err(|e| ApiError::internal(format!("parse semaphore closed: {e}")))?;

    let initial_snapshot = tokio::task::spawn_blocking({
        let state_arc = Arc::clone(&state_arc);
        move || {
            let _permit = permit;
            let mut state = state_arc.blocking_lock();
            state.advance_from_disk();
            let tools = Arc::new(state.ensure_tools().to_vec());
            let diffs = state.ensure_diffs();
            let usage = state.ensure_usage(&reg);
            let checklists = state.ensure_checklists();
            let checklist = checklists.last().cloned();
            let pending_question = state.ensure_pending_question();
            SessionWatchBroadcast {
                etag: state.etag(),
                revision: state.revision(),
                byte_offset: state.byte_offset(),
                is_delta: false,
                tools_total: tools.len(),
                tools,
                diffs_total: diffs.len(),
                diffs,
                usage,
                checklist,
                checklists,
                pending_question,
                subagents_changed: false,
            }
        }
    })
    .await
    .map_err(|e| ApiError::internal(format!("initial session snapshot failed: {e}")))?;

    // 2. Subscribe to (or spawn) the deduplicated watcher task for this session.
    let watch_key: SessionWatchKey = (canonical.clone(), q.path.clone(), subagent_dir.clone());
    let rx = {
        let mut watchers = svc.session_watchers.lock().await;
        if let Some(existing_tx) = watchers.get(&watch_key)
            && existing_tx.receiver_count() > 0
        {
            existing_tx.subscribe()
        } else {
            let (tx, rx) = broadcast::channel(32);
            watchers.insert(watch_key.clone(), tx.clone());
            let svc_w = Arc::clone(&svc);
            let state_w = Arc::clone(&state_arc);
            let watch_key_w = watch_key.clone();
            let path_buf_w = PathBuf::from(&q.path);
            let subagent_path_w = subagent_dir.as_ref().map(PathBuf::from);
            let initial_rev = initial_snapshot.revision;
            let initial_fp = FileStatFingerprint::for_path(&path_buf_w);

            tokio::spawn(async move {
                let mut ticker = tokio::time::interval(SESSION_WATCH_POLL_INTERVAL);
                ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                let mut last_fp = initial_fp;
                let mut last_sub_fp = subagent_path_w.as_deref().and_then(subagent_dir_fingerprint);
                let mut last_rev = initial_rev;

                loop {
                    ticker.tick().await;
                    if tx.receiver_count() == 0 {
                        break;
                    }

                    let curr_fp = FileStatFingerprint::for_path(&path_buf_w);
                    let curr_sub_fp = subagent_path_w
                        .as_deref()
                        .and_then(subagent_dir_fingerprint);

                    let file_changed = curr_fp != last_fp;
                    let sub_changed = curr_sub_fp != last_sub_fp;
                    if !file_changed && !sub_changed {
                        continue;
                    }
                    last_fp = curr_fp;
                    last_sub_fp = curr_sub_fp;

                    let reg_c = Arc::clone(&svc_w.registry);
                    let state_c = Arc::clone(&state_w);
                    let Ok(permit) = svc_w.parse_semaphore.clone().acquire_owned().await else {
                        break;
                    };
                    let prev_rev = last_rev;
                    let parsed = tokio::task::spawn_blocking(move || {
                        let _permit = permit;
                        let mut state = state_c.blocking_lock();
                        let outcome = state.advance_from_disk();
                        let curr_rev = state.revision();
                        if matches!(outcome, AdvanceOutcome::Unchanged) && !sub_changed {
                            return None;
                        }
                        let is_delta = file_changed
                            && prev_rev > 0
                            && state.can_serve_delta(prev_rev)
                            && prev_rev < curr_rev;
                        let (tools, tools_total) = if is_delta {
                            let (changed, total) = state.tools_since(prev_rev);
                            (Arc::new(changed.into_iter().cloned().collect()), total)
                        } else if file_changed {
                            let all = state.ensure_tools().to_vec();
                            let total = all.len();
                            (Arc::new(all), total)
                        } else {
                            let total = state.ensure_tools().len();
                            (Arc::new(Vec::new()), total)
                        };
                        let (diffs, diffs_total) = if is_delta {
                            let (changed, total) = state.diffs_since(prev_rev);
                            (Arc::new(changed), total)
                        } else if file_changed {
                            let all = state.ensure_diffs();
                            let total = all.len();
                            (all, total)
                        } else {
                            let total = state.ensure_diffs().len();
                            (Arc::new(Vec::new()), total)
                        };
                        let usage = state.ensure_usage(&reg_c);
                        let checklists = state.ensure_checklists();
                        let checklist = checklists.last().cloned();
                        let pending_question = state.ensure_pending_question();
                        Some(SessionWatchBroadcast {
                            etag: state.etag(),
                            revision: curr_rev,
                            byte_offset: state.byte_offset(),
                            is_delta: is_delta || !file_changed,
                            tools,
                            tools_total,
                            diffs,
                            diffs_total,
                            usage,
                            checklist,
                            checklists,
                            pending_question,
                            subagents_changed: sub_changed,
                        })
                    })
                    .await;

                    if let Ok(Some(broadcast_event)) = parsed {
                        last_rev = broadcast_event.revision;
                        if tx.send(broadcast_event).is_err() {
                            break;
                        }
                    }
                }

                let mut map = svc_w.session_watchers.lock().await;
                if map
                    .get(&watch_key_w)
                    .is_some_and(|existing| existing.receiver_count() == 0)
                {
                    map.remove(&watch_key_w);
                }
            });
            rx
        }
    };

    let init_payload = project_stream_payload(&initial_snapshot, include_tool_output, max_patch_bytes);
    let init_stream = tokio_stream::once(Ok::<SseEvent, Infallible>(
        SseEvent::default()
            .event("session_snapshot")
            .data(init_payload.to_string()),
    ));

    let live_stream = BroadcastStream::new(rx).filter_map(move |msg| match msg {
        Ok(ev) => {
            let payload = project_stream_payload(&ev, include_tool_output, max_patch_bytes);
            Some(Ok::<SseEvent, Infallible>(
                SseEvent::default()
                    .event("session_delta")
                    .data(payload.to_string()),
            ))
        }
        Err(_) => None,
    });

    Ok(Sse::new(init_stream.chain(live_stream)).keep_alive(
        KeepAlive::new()
            .interval(Duration::from_secs(15))
            .text("ping"),
    ))
}

async fn query_session(
    State(ctx): State<AppContext>,
    Json(req): Json<SessionQueryRequest>,
) -> Result<Json<SessionQueryResponse>, ApiError> {
    let resp = execute_session_query(&ctx.agent_core, req).await?;
    Ok(Json(resp))
}

#[derive(Debug, Deserialize)]
struct BatchSessionItem {
    #[serde(default)]
    key: Option<String>,
    agent_id: String,
    path: String,
    #[serde(default)]
    if_none_match: Option<String>,
    #[serde(default)]
    fallback_epoch_secs: Option<f64>,
}

#[derive(Debug, Deserialize)]
struct BatchSessionsRequest {
    items: Vec<BatchSessionItem>,
    #[serde(default)]
    fields: Vec<String>,
    #[serde(default)]
    limit: Option<usize>,
    #[serde(default)]
    offset: Option<usize>,
    #[serde(default)]
    tail: Option<usize>,
    #[serde(default)]
    since_secs: Option<f64>,
    #[serde(default)]
    include_tool_output: Option<bool>,
    #[serde(default)]
    max_concurrency: Option<usize>,
}

#[derive(Debug, Serialize)]
struct BatchSessionResultEntry {
    key: String,
    #[serde(flatten)]
    result: SessionQueryResponse,
}

async fn batch_query_sessions(
    State(ctx): State<AppContext>,
    Json(req): Json<BatchSessionsRequest>,
) -> Result<Json<Value>, ApiError> {
    if req.items.len() > MAX_BATCH_ITEMS {
        return Err(ApiError::bad_request(format!(
            "batch exceeds maximum size of {MAX_BATCH_ITEMS} items"
        )));
    }
    let svc = Arc::clone(&ctx.agent_core);
    let batch_limit = req
        .max_concurrency
        .unwrap_or(svc.max_concurrency)
        .clamp(1, svc.max_concurrency);
    let batch_sem = Arc::new(Semaphore::new(batch_limit));
    let mut join_set = JoinSet::new();

    for (idx, item) in req.items.into_iter().enumerate() {
        let key = item.key.unwrap_or_else(|| item.path.clone());
        let sub_req = SessionQueryRequest {
            agent_id: item.agent_id,
            path: item.path,
            fields: req.fields.clone(),
            if_none_match: item.if_none_match,
            after_revision: None,
            fallback_epoch_secs: item.fallback_epoch_secs,
            limit: req.limit,
            offset: req.offset,
            tail: req.tail,
            since_secs: req.since_secs,
            include_tool_output: req.include_tool_output,
            max_patch_bytes: None,
        };
        let svc_c = Arc::clone(&svc);
        let sem_c = Arc::clone(&batch_sem);
        join_set.spawn(async move {
            let _permit = sem_c.acquire_owned().await.ok();
            let res = execute_session_query(&svc_c, sub_req).await;
            (idx, key, res)
        });
    }

    let mut ordered: Vec<Option<BatchSessionResultEntry>> = Vec::new();
    while let Some(joined) = join_set.join_next().await {
        if let Ok((idx, key, Ok(result))) = joined {
            if ordered.len() <= idx {
                ordered.resize_with(idx + 1, || None);
            }
            ordered[idx] = Some(BatchSessionResultEntry { key, result });
        }
    }

    let results: Vec<BatchSessionResultEntry> = ordered.into_iter().flatten().collect();
    Ok(Json(json!({
        "ok": true,
        "results": results,
    })))
}

// MARK: - Cursor `store.db` Reader

#[derive(Debug, Deserialize)]
struct CursorStoreQueryRequest {
    #[serde(default)]
    db_path: Option<String>,
    #[serde(default)]
    transcript_path: Option<String>,
    #[serde(default)]
    session_id: Option<String>,
    #[serde(default)]
    vscdb_path: Option<String>,
    #[serde(default)]
    root_blob_base64: Option<String>,
    /// Requested fields: `"context_usage"`, `"messages"`, `"store_path"`, `"freshness"`, `"auth_token"`.
    #[serde(default)]
    fields: Vec<String>,
    #[serde(default)]
    if_none_match: Option<String>,
    #[serde(default)]
    limit: Option<usize>,
    #[serde(default)]
    offset: Option<usize>,
    #[serde(default)]
    tail: Option<usize>,
}

async fn query_cursor_store(
    State(ctx): State<AppContext>,
    Json(req): Json<CursorStoreQueryRequest>,
) -> Result<Json<Value>, ApiError> {
    let svc = &ctx.agent_core;

    if let Some(ref b64) = req.root_blob_base64 {
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(b64.trim())
            .map_err(|e| ApiError::bad_request(format!("invalid root_blob_base64: {e}")))?;
        let parsed = cursor_store::parse_root_blob_context_usage(&bytes).map(
            |(used_tokens, window_limit)| CursorContextUsage {
                used_tokens,
                window_limit,
                last_used_model: None,
            },
        );
        return Ok(Json(json!({
            "ok": true,
            "not_modified": false,
            "context_usage": parsed,
        })));
    }

    let fields: HashSet<String> = if req.fields.is_empty() {
        ["context_usage"].into_iter().map(str::to_string).collect()
    } else {
        req.fields
            .iter()
            .map(|f| f.trim().to_ascii_lowercase())
            .collect()
    };

    if fields.len() == 1 && fields.contains("auth_token") {
        let vscdb = req.vscdb_path.filter(|s| !s.trim().is_empty()).map(PathBuf::from);
        let token = svc
            .run_blocking_bounded(move || cursor_store::read_cursor_auth_token(vscdb.as_deref()))
            .await?;
        return Ok(Json(json!({
            "ok": true,
            "not_modified": false,
            "auth_token": token,
        })));
    }

    let resolved_db: Option<PathBuf> = if let Some(ref db) = req.db_path
        && !db.trim().is_empty()
    {
        Some(PathBuf::from(db))
    } else if req.transcript_path.is_some() || req.session_id.is_some() {
        let tp = req.transcript_path.clone().unwrap_or_default();
        let sid = req.session_id.clone();
        svc.run_blocking_bounded(move || cursor_store::store_db_path(&tp, sid.as_deref()))
            .await?
    } else {
        return Err(ApiError::bad_request(
            "must provide db_path, transcript_path, session_id, root_blob_base64, or fields=[\"auth_token\"]",
        ));
    };

    let Some(db_path) = resolved_db else {
        let mut out = serde_json::Map::new();
        out.insert("ok".to_string(), json!(true));
        out.insert("not_modified".to_string(), json!(false));
        out.insert("db_path".to_string(), Value::Null);
        out.insert("freshness".to_string(), Value::Null);
        out.insert("context_usage".to_string(), Value::Null);
        out.insert("messages".to_string(), Value::Null);
        if fields.contains("auth_token") {
            let vscdb = req.vscdb_path.filter(|s| !s.trim().is_empty()).map(PathBuf::from);
            let token = svc
                .run_blocking_bounded(move || cursor_store::read_cursor_auth_token(vscdb.as_deref()))
                .await?;
            out.insert("auth_token".to_string(), json!(token));
        }
        return Ok(Json(Value::Object(out)));
    };

    let fp = FileFingerprint::for_path(&db_path);
    let etag = fp.as_ref().map(FileFingerprint::etag);
    if let (Some(req_etag), Some(cur_etag)) = (req.if_none_match.as_deref(), etag.as_deref())
        && req_etag == cur_etag
    {
        return Ok(Json(json!({
            "ok": true,
            "etag": etag,
            "not_modified": true,
        })));
    }

    let fp_tag = etag.clone().unwrap_or_else(|| "missing".to_string());

    let mut out = serde_json::Map::new();
    out.insert("ok".to_string(), json!(true));
    if let Some(e) = etag {
        out.insert("etag".to_string(), json!(e));
    }
    out.insert("not_modified".to_string(), json!(false));

    if fields.contains("store_path") {
        out.insert(
            "db_path".to_string(),
            json!(db_path.to_string_lossy().into_owned()),
        );
    }

    if fields.contains("freshness") {
        let p = db_path.clone();
        let freshness: Option<CursorStoreFreshness> = svc
            .run_blocking_bounded(move || cursor_store::store_freshness(&p))
            .await?;
        out.insert("freshness".to_string(), json!(freshness));
    }

    if fields.contains("auth_token") {
        let vscdb = req.vscdb_path.filter(|s| !s.trim().is_empty()).map(PathBuf::from);
        let token = svc
            .run_blocking_bounded(move || cursor_store::read_cursor_auth_token(vscdb.as_deref()))
            .await?;
        out.insert("auth_token".to_string(), json!(token));
    }

    if fields.contains("context_usage") {
        let key = format!("cursor_ctx:{}:{fp_tag}", db_path.display());
        let p = db_path.clone();
        let val = svc
            .cached_parse(key, move || {
                let usage = cursor_store::load_context_usage_from_db(&p);
                serde_json::to_value(usage).map_err(|e| e.to_string())
            })
            .await?;
        out.insert("context_usage".to_string(), (*val).clone());
    }

    if fields.contains("messages") {
        let key = format!("cursor_msgs:{}:{fp_tag}", db_path.display());
        let p = db_path.clone();
        let val = svc
            .cached_parse(key, move || {
                let msgs = cursor_store::load_messages_from_db(&p);
                serde_json::to_value(msgs).map_err(|e| e.to_string())
            })
            .await?;
        let parsed: Option<Vec<CursorStoreMessage>> =
            serde_json::from_value((*val).clone()).unwrap_or(None);
        if let Some(msgs) = parsed {
            let total = msgs.len();
            let sliced = slice_window(msgs, req.offset, req.limit, req.tail);
            out.insert("messages_total".to_string(), json!(total));
            out.insert("messages".to_string(), json!(sliced));
        } else {
            out.insert("messages".to_string(), Value::Null);
        }
    }

    Ok(Json(Value::Object(out)))
}

// MARK: - Subagents Query & Batch Query

#[derive(Debug, Clone, Deserialize)]
struct SubagentQueryRequest {
    /// One of: `codex_meta`, `codex_meta_prefix`, `claude_meta`, `claude_stats`,
    /// `codex_stats`, `cursor_parent_tasks`, `cursor_stats`, `agy_invoke_meta`,
    /// `agy_count`, `quick_count`, `discover_tree`.
    kind: String,
    #[serde(default)]
    agent_id: Option<String>,
    #[serde(default)]
    path: Option<String>,
    #[serde(default)]
    sessions_root: Option<String>,
    #[serde(default)]
    prefix: Option<String>,
    #[serde(default)]
    fallback_thread_id: Option<String>,
    #[serde(default)]
    parent_session_id: Option<String>,
}

async fn execute_subagent_query(
    svc: &AgentCoreService,
    req: SubagentQueryRequest,
) -> Result<Value, ApiError> {
    match req.kind.as_str() {
        "codex_meta_prefix" => {
            let prefix = req
                .prefix
                .ok_or_else(|| ApiError::bad_request("prefix required"))?;
            let fallback = req.fallback_thread_id.unwrap_or_default();
            let meta: Option<CodexRolloutSubagentMeta> =
                subagents::parse_codex_rollout_subagent_meta_prefix(&prefix, &fallback);
            Ok(json!({ "ok": true, "meta": meta }))
        }
        "codex_meta" => {
            let path_str = req
                .path
                .ok_or_else(|| ApiError::bad_request("path required"))?;
            let p = PathBuf::from(&path_str);
            let fp = FileFingerprint::for_path(&p)
                .map(|f| f.etag())
                .unwrap_or_else(|| "missing".to_string());
            let key = format!("sub_codex_meta:{path_str}:{fp}");
            let val = svc
                .cached_parse(key, move || {
                    let meta = subagents::parse_codex_rollout_subagent_meta_path(&p);
                    serde_json::to_value(meta).map_err(|e| e.to_string())
                })
                .await?;
            Ok(json!({ "ok": true, "meta": *val }))
        }
        "claude_meta" => {
            let path_str = req
                .path
                .ok_or_else(|| ApiError::bad_request("path required"))?;
            let p = PathBuf::from(&path_str);
            let fp = FileFingerprint::for_path(&p)
                .map(|f| f.etag())
                .unwrap_or_else(|| "missing".to_string());
            let key = format!("sub_claude_meta:{path_str}:{fp}");
            let val = svc
                .cached_parse(key, move || {
                    let meta: Option<ClaudeSubagentMeta> = subagents::parse_claude_subagent_meta(&p);
                    serde_json::to_value(meta).map_err(|e| e.to_string())
                })
                .await?;
            Ok(json!({ "ok": true, "meta": *val }))
        }
        "claude_stats" => {
            let path_str = req
                .path
                .ok_or_else(|| ApiError::bad_request("path required"))?;
            let p = PathBuf::from(&path_str);
            let fp = FileFingerprint::for_path(&p)
                .map(|f| f.etag())
                .unwrap_or_else(|| "missing".to_string());
            let key = format!("sub_claude_stats:{path_str}:{fp}");
            let val = svc
                .cached_parse(key, move || {
                    let stats: ClaudeSubagentStats =
                        subagents::parse_claude_subagent_jsonl_stats(&p);
                    serde_json::to_value(stats).map_err(|e| e.to_string())
                })
                .await?;
            Ok(json!({ "ok": true, "stats": *val }))
        }
        "codex_stats" => {
            let path_str = req
                .path
                .ok_or_else(|| ApiError::bad_request("path required"))?;
            let p = PathBuf::from(&path_str);
            let fp = FileFingerprint::for_path(&p)
                .map(|f| f.etag())
                .unwrap_or_else(|| "missing".to_string());
            let key = format!("sub_codex_stats:{path_str}:{fp}");
            let val = svc
                .cached_parse(key, move || {
                    let stats: CodexRolloutStats = subagents::parse_codex_rollout_stats(&p);
                    serde_json::to_value(stats).map_err(|e| e.to_string())
                })
                .await?;
            Ok(json!({ "ok": true, "stats": *val }))
        }
        "cursor_parent_tasks" => {
            let path_str = req
                .path
                .ok_or_else(|| ApiError::bad_request("path required"))?;
            let p = PathBuf::from(&path_str);
            let fp = FileFingerprint::for_path(&p)
                .map(|f| f.etag())
                .unwrap_or_else(|| "missing".to_string());
            let key = format!("sub_cursor_parent:{path_str}:{fp}");
            let val = svc
                .cached_parse(key, move || {
                    let calls: Vec<CursorParentTaskCall> =
                        subagents::parse_cursor_parent_task_calls(&p);
                    serde_json::to_value(calls).map_err(|e| e.to_string())
                })
                .await?;
            Ok(json!({ "ok": true, "calls": *val }))
        }
        "cursor_stats" => {
            let path_str = req
                .path
                .ok_or_else(|| ApiError::bad_request("path required"))?;
            let p = PathBuf::from(&path_str);
            let fp = FileFingerprint::for_path(&p)
                .map(|f| f.etag())
                .unwrap_or_else(|| "missing".to_string());
            let key = format!("sub_cursor_stats:{path_str}:{fp}");
            let val = svc
                .cached_parse(key, move || {
                    let stats: CursorSubagentStats = subagents::parse_cursor_subagent_jsonl(&p);
                    serde_json::to_value(stats).map_err(|e| e.to_string())
                })
                .await?;
            Ok(json!({ "ok": true, "stats": *val }))
        }
        "agy_invoke_meta" => {
            let path_str = req
                .path
                .ok_or_else(|| ApiError::bad_request("path required"))?;
            let p = PathBuf::from(&path_str);
            let fp = FileFingerprint::for_path(&p)
                .map(|f| f.etag())
                .unwrap_or_else(|| "missing".to_string());
            let key = format!("sub_agy_meta:{path_str}:{fp}");
            let val = svc
                .cached_parse(key, move || {
                    let map: HashMap<String, AgyInvokeSubagentMeta> =
                        subagents::parse_agy_invoke_subagent_metadata(&p);
                    serde_json::to_value(map).map_err(|e| e.to_string())
                })
                .await?;
            Ok(json!({ "ok": true, "meta_by_conversation": *val }))
        }
        "agy_count" => {
            let parent_id = req
                .parent_session_id
                .ok_or_else(|| ApiError::bad_request("parent_session_id required"))?;
            let path_str = req
                .path
                .ok_or_else(|| ApiError::bad_request("path required"))?;
            let p = PathBuf::from(path_str);
            let count = svc
                .run_blocking_bounded(move || subagents::agy_subagent_count(&parent_id, &p))
                .await?;
            Ok(json!({ "ok": true, "count": count }))
        }
        "quick_count" => {
            let agent_id = req
                .agent_id
                .ok_or_else(|| ApiError::bad_request("agent_id required"))?;
            let parent_id = req.parent_session_id.unwrap_or_default();
            let path = PathBuf::from(req.path.unwrap_or_default());
            let sessions_root = req
                .sessions_root
                .filter(|s| !s.trim().is_empty())
                .map(PathBuf::from);
            let count = svc
                .run_blocking_bounded(move || {
                    subagents::quick_subagent_count(
                        &agent_id,
                        &parent_id,
                        &path,
                        sessions_root.as_deref(),
                    )
                })
                .await?;
            Ok(json!({ "ok": true, "count": count }))
        }
        "discover_tree" => {
            let agent_id = req
                .agent_id
                .ok_or_else(|| ApiError::bad_request("agent_id required"))?;
            let parent_id = req.parent_session_id.unwrap_or_default();
            let path = PathBuf::from(req.path.unwrap_or_default());
            let sessions_root = req
                .sessions_root
                .filter(|s| !s.trim().is_empty())
                .map(PathBuf::from);
            let store = Arc::clone(&svc.session_store);
            let reg = Arc::clone(&svc.registry);
            let nodes: Vec<DiscoveredSubagentNode> = svc
                .run_blocking_bounded(move || {
                    subagents::discover_subagent_nodes(
                        &agent_id,
                        &parent_id,
                        &path,
                        sessions_root.as_deref(),
                        &store,
                        &reg,
                    )
                })
                .await?;
            Ok(json!({ "ok": true, "nodes": nodes }))
        }
        other => Err(ApiError::bad_request(format!(
            "unsupported subagent query kind: {other}"
        ))),
    }
}

async fn query_subagent(
    State(ctx): State<AppContext>,
    Json(req): Json<SubagentQueryRequest>,
) -> Result<Json<Value>, ApiError> {
    let val = execute_subagent_query(&ctx.agent_core, req).await?;
    Ok(Json(val))
}

#[derive(Debug, Deserialize)]
struct BatchSubagentsRequest {
    items: Vec<SubagentQueryRequest>,
}

async fn batch_query_subagents(
    State(ctx): State<AppContext>,
    Json(req): Json<BatchSubagentsRequest>,
) -> Result<Json<Value>, ApiError> {
    if req.items.len() > MAX_BATCH_ITEMS {
        return Err(ApiError::bad_request(format!(
            "batch exceeds maximum size of {MAX_BATCH_ITEMS} items"
        )));
    }
    let svc = Arc::clone(&ctx.agent_core);
    let mut join_set = JoinSet::new();
    for (idx, item) in req.items.into_iter().enumerate() {
        let svc_c = Arc::clone(&svc);
        join_set.spawn(async move {
            let res = execute_subagent_query(&svc_c, item)
                .await
                .unwrap_or_else(|e| json!({ "ok": false, "error": e.message }));
            (idx, res)
        });
    }
    let mut ordered: Vec<Value> = vec![Value::Null; join_set.len()];
    while let Some(joined) = join_set.join_next().await {
        if let Ok((idx, val)) = joined
            && idx < ordered.len()
        {
            ordered[idx] = val;
        }
    }
    Ok(Json(json!({ "ok": true, "results": ordered })))
}

// MARK: - Live Signals, Model Catalogs, Launch Flags, Diffs, Locator, CWD

#[derive(Debug, Deserialize)]
struct ParseSignalsRequest {
    agent_id: String,
    jsonl: String,
}

async fn parse_signals(
    State(ctx): State<AppContext>,
    Json(req): Json<ParseSignalsRequest>,
) -> Json<Value> {
    let canonical = ctx.agent_core.registry.canonical_desktop_id(&req.agent_id);
    let signals = match canonical.as_str() {
        "claude" => transcript_signals::parse_latest_claude_signals(&req.jsonl),
        "codex" | "traecli" => transcript_signals::parse_latest_codex_signals(&req.jsonl),
        _ => None,
    };
    Json(json!({ "ok": true, "signals": signals }))
}

#[derive(Debug, Default, Deserialize)]
struct CodexRateLimitsRequest {
    #[serde(default)]
    jsonl: Option<String>,
    #[serde(default)]
    fallback_secs: Option<f64>,
    #[serde(default)]
    codex_home: Option<String>,
}

async fn query_codex_rate_limits(
    State(ctx): State<AppContext>,
    body: Option<Json<CodexRateLimitsRequest>>,
) -> Result<Json<Value>, ApiError> {
    let req = body.map(|Json(r)| r).unwrap_or_default();
    let snapshot: Option<CodexRolloutRateLimitsSnapshot> = if let Some(jsonl) = req.jsonl {
        let fallback = req.fallback_secs.unwrap_or(0.0);
        transcript_signals::parse_codex_rollout_rate_limits(&jsonl, fallback)
    } else {
        let codex_home = req
            .codex_home
            .filter(|s| !s.trim().is_empty())
            .map(PathBuf::from);
        ctx.agent_core
            .run_blocking_bounded(move || {
                transcript_signals::load_latest_codex_rollout_rate_limits(codex_home.as_deref())
            })
            .await?
    };
    Ok(Json(json!({
        "ok": true,
        "snapshot": snapshot,
    })))
}

#[derive(Debug, Deserialize)]
struct ScanRolloutsRequest {
    provider: String,
    #[serde(default)]
    bases: Vec<String>,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(default)]
    limit: Option<usize>,
    #[serde(default)]
    lookback_days: Option<u32>,
}

async fn scan_rollout_sessions(
    State(ctx): State<AppContext>,
    Json(req): Json<ScanRolloutsRequest>,
) -> Result<Json<Value>, ApiError> {
    let provider = req.provider;
    let bases: Vec<PathBuf> = req
        .bases
        .into_iter()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .collect();
    let cwd = req.cwd;
    let limit = req.limit;
    let lookback_days = req.lookback_days;
    let store = Arc::clone(&ctx.agent_core.session_store);
    let daemon_store = Arc::clone(&ctx.store);
    let data_dir = ctx.config.data_dir.clone();
    let sessions: Vec<ScannedRolloutSession> = ctx
        .agent_core
        .run_blocking_bounded(move || {
            let home = std::env::var("HOME")
                .ok()
                .map(PathBuf::from)
                .unwrap_or_default();
            let exclusion = BotExecutionExclusionFilter::from_store(&daemon_store, &data_dir, &home);
            let bases_slice = if bases.is_empty() {
                None
            } else {
                Some(bases.as_slice())
            };
            project_catalog::scan_rollout_sessions_filtered(
                &provider,
                bases_slice,
                cwd.as_deref(),
                limit,
                lookback_days,
                &store,
                Some(exclusion.as_matcher()),
            )
        })
        .await?;
    Ok(Json(json!({
        "ok": true,
        "sessions": sessions,
    })))
}

#[derive(Debug, Deserialize)]
struct ModelCatalogRequest {
    #[serde(default)]
    action: Option<String>,
    #[serde(default)]
    agent_id: Option<String>,
    #[serde(default)]
    working_directory: Option<String>,
    #[serde(default)]
    home_directory: Option<String>,
    #[serde(default)]
    raw_model_id: Option<String>,
}

async fn query_model_catalog(
    State(ctx): State<AppContext>,
    Json(req): Json<ModelCatalogRequest>,
) -> Result<Json<Value>, ApiError> {
    let action = req.action.as_deref().unwrap_or("load");
    match action {
        "presets" => {
            let agent = req
                .agent_id
                .ok_or_else(|| ApiError::bad_request("agent_id required"))?;
            let presets: Vec<LiveModelOption> = transcript_signals::static_presets(&agent);
            Ok(Json(json!({ "ok": true, "presets": presets })))
        }
        "format_name" => {
            let raw = req
                .raw_model_id
                .ok_or_else(|| ApiError::bad_request("raw_model_id required"))?;
            let display = transcript_signals::format_claude_model_display_name(&raw);
            Ok(Json(json!({ "ok": true, "display_name": display })))
        }
        _ => {
            let agent = req
                .agent_id
                .ok_or_else(|| ApiError::bad_request("agent_id required"))?;
            let home = req
                .home_directory
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from(std::env::var("HOME").unwrap_or_default()));
            let wd = req.working_directory;
            let snapshot: LiveModelCatalogSnapshot = ctx
                .agent_core
                .run_blocking_bounded(move || {
                    transcript_signals::load_live_model_catalog(&agent, wd.as_deref(), &home)
                })
                .await?;
            Ok(Json(json!({ "ok": true, "catalog": snapshot })))
        }
    }
}

#[derive(Debug, Deserialize)]
struct ExtractLaunchFlagsRequest {
    #[serde(default)]
    executable_path: Option<String>,
    #[serde(default)]
    arguments: Option<Vec<String>>,
    #[serde(default)]
    shell_command: Option<String>,
}

async fn extract_launch_flags(
    Json(req): Json<ExtractLaunchFlagsRequest>,
) -> Result<Json<Value>, ApiError> {
    let invocation: Option<ExtractedAgentInvocation> = if let Some(cmd) = req.shell_command {
        launch_flags::extract_from_shell_command(&cmd)
    } else if let Some(args) = req.arguments {
        launch_flags::extract_from_argv(req.executable_path.as_deref(), &args)
    } else {
        return Err(ApiError::bad_request(
            "must provide arguments or shell_command",
        ));
    };
    Ok(Json(json!({ "ok": true, "invocation": invocation })))
}

#[derive(Debug, Deserialize)]
struct MergePermissionModeRequest {
    #[serde(default)]
    raw_permission_mode: Option<String>,
    agent_id: String,
    arguments: Vec<String>,
    #[serde(default)]
    override_existing: bool,
}

async fn merge_permission_mode(
    State(ctx): State<AppContext>,
    Json(req): Json<MergePermissionModeRequest>,
) -> Json<Value> {
    let merged = launch_flags::merging_permission_mode(
        req.raw_permission_mode.as_deref(),
        &req.agent_id,
        &req.arguments,
        req.override_existing,
        &ctx.agent_core.registry,
    );
    Json(json!({ "ok": true, "arguments": merged }))
}

#[derive(Debug, Deserialize)]
struct DeduplicateFlagsRequest {
    arguments: Vec<String>,
}

async fn deduplicate_launch_flags(Json(req): Json<DeduplicateFlagsRequest>) -> Json<Value> {
    let deduped = launch_flags::deduplicate_arguments(&req.arguments);
    Json(json!({ "ok": true, "arguments": deduped }))
}

#[derive(Debug, Deserialize)]
struct UnifiedDiffRequest {
    path: String,
    old_text: String,
    new_text: String,
    #[serde(default = "default_context_lines")]
    context_lines: usize,
}

fn default_context_lines() -> usize {
    3
}

async fn compute_unified_diff(
    State(ctx): State<AppContext>,
    Json(req): Json<UnifiedDiffRequest>,
) -> Result<Json<Value>, ApiError> {
    let patch = ctx
        .agent_core
        .run_blocking_bounded(move || {
            diffs::unified_diff(&req.path, &req.old_text, &req.new_text, req.context_lines)
        })
        .await?;
    Ok(Json(json!({ "ok": true, "patch": patch })))
}

#[derive(Debug, Deserialize)]
struct ApplyPatchRequest {
    patch_text: String,
}

async fn parse_apply_patch(
    State(ctx): State<AppContext>,
    Json(req): Json<ApplyPatchRequest>,
) -> Result<Json<Value>, ApiError> {
    let records = ctx
        .agent_core
        .run_blocking_bounded(move || {
            diffs::parse_codex_apply_patch(&req.patch_text, "patch", "apply_patch", None, None)
        })
        .await?;
    Ok(Json(json!({ "ok": true, "diffs": records })))
}

#[derive(Debug, Deserialize)]
struct ContributionDiffsRequest {
    session_id: String,
    #[serde(default)]
    log_directory: Option<String>,
}

async fn load_contribution_diffs(
    State(ctx): State<AppContext>,
    Json(req): Json<ContributionDiffsRequest>,
) -> Result<Json<Value>, ApiError> {
    let session_id = req.session_id;
    let log_dir = req
        .log_directory
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from);
    let records = ctx
        .agent_core
        .run_blocking_bounded(move || {
            diffs::load_contribution_diffs(&session_id, log_dir.as_deref())
        })
        .await?;
    Ok(Json(json!({ "ok": true, "diffs": records })))
}

#[derive(Debug, Deserialize)]
struct LocateTranscriptRequest {
    executor_id: String,
    cli_session_id: String,
    #[serde(default)]
    workspace_path: Option<String>,
    #[serde(default)]
    adeck_daemon_data_dir: Option<String>,
    #[serde(default)]
    home_dir: Option<String>,
}

async fn locate_transcript_path(
    State(ctx): State<AppContext>,
    Json(req): Json<LocateTranscriptRequest>,
) -> Result<Json<Value>, ApiError> {
    let data_dir = req
        .adeck_daemon_data_dir
        .map(PathBuf::from)
        .unwrap_or_else(|| ctx.config.data_dir.clone());
    let home_dir = req
        .home_dir
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(std::env::var("HOME").unwrap_or_default()));
    let found = ctx
        .agent_core
        .run_blocking_bounded(move || {
            transcript_paths::locate_underlying_cli_transcript(
                &req.executor_id,
                &req.cli_session_id,
                req.workspace_path.as_deref(),
                &data_dir,
                &home_dir,
            )
        })
        .await?;
    Ok(Json(json!({ "ok": true, "path": found })))
}

// MARK: - Codex First-Line CWD Scanning (Single-Shot + Stateful Streaming)

#[derive(Debug, Deserialize)]
struct ScanCwdRequest {
    #[serde(default)]
    path: Option<String>,
    #[serde(default)]
    bytes_base64: Option<String>,
}

async fn scan_cwd(
    State(ctx): State<AppContext>,
    Json(req): Json<ScanCwdRequest>,
) -> Result<Json<Value>, ApiError> {
    if let Some(b64) = req.bytes_base64 {
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(b64.trim())
            .map_err(|e| ApiError::bad_request(format!("invalid bytes_base64: {e}")))?;
        let cwd = transcript_signals::scan_codex_first_line_cwd_bytes(&bytes);
        return Ok(Json(json!({ "ok": true, "cwd": cwd })));
    }
    let path_str = req
        .path
        .ok_or_else(|| ApiError::bad_request("must provide path or bytes_base64"))?;
    let p = PathBuf::from(&path_str);
    let fp = FileFingerprint::for_path(&p)
        .map(|f| f.etag())
        .unwrap_or_else(|| "missing".to_string());
    let key = format!("cwd:{path_str}:{fp}");
    let val = ctx
        .agent_core
        .cached_parse(key, move || {
            let cwd = transcript_signals::extract_codex_first_line_cwd(&p);
            serde_json::to_value(cwd).map_err(|e| e.to_string())
        })
        .await?;
    Ok(Json(json!({ "ok": true, "cwd": *val })))
}

#[derive(Debug, Deserialize)]
struct ScanCwdBatchRequest {
    paths: Vec<String>,
    #[serde(default)]
    max_concurrency: Option<usize>,
}

/// Scans first-line CWD metadata for up to `MAX_BATCH_ITEMS` rollout files in
/// parallel under a bounded semaphore to eliminate N+1 directory-index requests.
async fn scan_cwd_batch(
    State(ctx): State<AppContext>,
    Json(req): Json<ScanCwdBatchRequest>,
) -> Result<Json<Value>, ApiError> {
    if req.paths.len() > MAX_BATCH_ITEMS {
        return Err(ApiError::bad_request(format!(
            "batch exceeds maximum size of {MAX_BATCH_ITEMS} paths"
        )));
    }
    let svc = Arc::clone(&ctx.agent_core);
    let batch_limit = req
        .max_concurrency
        .unwrap_or(svc.max_concurrency)
        .clamp(1, svc.max_concurrency);
    let batch_sem = Arc::new(Semaphore::new(batch_limit));
    let mut join_set = JoinSet::new();

    for path_str in req.paths {
        let svc_c = Arc::clone(&svc);
        let sem_c = Arc::clone(&batch_sem);
        join_set.spawn(async move {
            let _permit = sem_c.acquire_owned().await.ok();
            let p = PathBuf::from(&path_str);
            let fp = FileFingerprint::for_path(&p)
                .map(|f| f.etag())
                .unwrap_or_else(|| "missing".to_string());
            let key = format!("cwd:{path_str}:{fp}");
            let res = svc_c
                .cached_parse(key, move || {
                    let cwd = transcript_signals::extract_codex_first_line_cwd(&p);
                    serde_json::to_value(cwd).map_err(|e| e.to_string())
                })
                .await;
            let cwd = res
                .ok()
                .and_then(|v| v.as_str().map(ToString::to_string));
            (path_str, cwd)
        });
    }

    let mut results = serde_json::Map::new();
    while let Some(joined) = join_set.join_next().await {
        if let Ok((path_str, Some(cwd))) = joined {
            results.insert(path_str, Value::String(cwd));
        }
    }
    Ok(Json(json!({ "ok": true, "results": Value::Object(results) })))
}

async fn create_cwd_scanner(State(ctx): State<AppContext>) -> Json<Value> {
    ctx.agent_core.evict_stale_cwd_scanners().await;
    let id = Uuid::new_v4().to_string();
    ctx.agent_core.cwd_scanners.lock().await.insert(
        id.clone(),
        ManagedCwdScanner {
            scanner: SessionMetadataCwdScanner::new(),
            last_used: Instant::now(),
        },
    );
    Json(json!({ "ok": true, "scanner_id": id }))
}

#[derive(Debug, Deserialize)]
struct ConsumeCwdScannerRequest {
    bytes_base64: String,
}

async fn consume_cwd_scanner(
    State(ctx): State<AppContext>,
    AxumPath(id): AxumPath<String>,
    Json(req): Json<ConsumeCwdScannerRequest>,
) -> Result<Json<Value>, ApiError> {
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(req.bytes_base64.trim())
        .map_err(|e| ApiError::bad_request(format!("invalid bytes_base64: {e}")))?;
    let mut map = ctx.agent_core.cwd_scanners.lock().await;
    let Some(entry) = map.get_mut(&id) else {
        return Err(ApiError::not_found(format!("unknown cwd scanner: {id}")));
    };
    entry.last_used = Instant::now();
    let cwd = entry.scanner.consume(&bytes);
    let finished = entry.scanner.is_finished();
    if finished || cwd.is_some() {
        map.remove(&id);
    }
    Ok(Json(json!({
        "ok": true,
        "cwd": cwd,
        "finished": finished,
    })))
}

async fn delete_cwd_scanner(
    State(ctx): State<AppContext>,
    AxumPath(id): AxumPath<String>,
) -> Json<Value> {
    let removed = ctx
        .agent_core
        .cwd_scanners
        .lock()
        .await
        .remove(&id)
        .is_some();
    Json(json!({ "ok": true, "removed": removed }))
}

// MARK: - Stateful & Stateless Streaming Stdout Decoders

#[derive(Debug, Deserialize)]
struct CreateStreamDecoderRequest {
    agent_id: String,
}

async fn create_stream_decoder(
    State(ctx): State<AppContext>,
    Json(req): Json<CreateStreamDecoderRequest>,
) -> Json<Value> {
    ctx.agent_core.evict_stale_decoders().await;
    let decoder = ctx
        .agent_core
        .registry
        .driver(&req.agent_id)
        .map(|d| d.create_stream_decoder())
        .unwrap_or_else(|| {
            Box::new(adeck_agent_core::drivers::plain_text::PlainTextStreamDecoder::new())
        });
    let id = Uuid::new_v4().to_string();
    ctx.agent_core.decoders.lock().await.insert(
        id.clone(),
        ManagedStreamDecoder {
            decoder,
            last_used: Instant::now(),
        },
    );
    Json(json!({ "ok": true, "decoder_id": id }))
}

#[derive(Debug, Deserialize)]
struct PushStreamLinesRequest {
    #[serde(default)]
    line: Option<String>,
    #[serde(default)]
    lines: Vec<String>,
}

async fn push_stream_decoder_lines(
    State(ctx): State<AppContext>,
    AxumPath(id): AxumPath<String>,
    Json(req): Json<PushStreamLinesRequest>,
) -> Result<Json<Value>, ApiError> {
    let mut map = ctx.agent_core.decoders.lock().await;
    let Some(entry) = map.get_mut(&id) else {
        return Err(ApiError::not_found(format!(
            "unknown stream decoder: {id}"
        )));
    };
    entry.last_used = Instant::now();
    let mut events: Vec<CanonicalEvent> = Vec::new();
    if let Some(single) = req.line {
        events.extend(entry.decoder.push_line(&single));
    }
    for line in &req.lines {
        events.extend(entry.decoder.push_line(line));
    }
    Ok(Json(json!({ "ok": true, "events": events })))
}

#[derive(Debug, Deserialize)]
struct FinishStreamDecoderRequest {
    #[serde(default)]
    stderr: String,
}

async fn finish_stream_decoder(
    State(ctx): State<AppContext>,
    AxumPath(id): AxumPath<String>,
    Json(req): Json<FinishStreamDecoderRequest>,
) -> Result<Json<Value>, ApiError> {
    let entry = ctx
        .agent_core
        .decoders
        .lock()
        .await
        .remove(&id)
        .ok_or_else(|| ApiError::not_found(format!("unknown stream decoder: {id}")))?;
    let result: StreamFinishResult = entry.decoder.finish(&req.stderr);
    Ok(Json(json!({ "ok": true, "result": result })))
}

async fn delete_stream_decoder(
    State(ctx): State<AppContext>,
    AxumPath(id): AxumPath<String>,
) -> Json<Value> {
    let removed = ctx.agent_core.decoders.lock().await.remove(&id).is_some();
    Json(json!({ "ok": true, "removed": removed }))
}

#[derive(Debug, Deserialize)]
struct BatchStreamDecodeRequest {
    agent_id: String,
    lines: Vec<String>,
    #[serde(default)]
    stderr: String,
}

async fn decode_stream_batch(
    State(ctx): State<AppContext>,
    Json(req): Json<BatchStreamDecodeRequest>,
) -> Json<Value> {
    let mut decoder = ctx
        .agent_core
        .registry
        .driver(&req.agent_id)
        .map(|d| d.create_stream_decoder())
        .unwrap_or_else(|| {
            Box::new(adeck_agent_core::drivers::plain_text::PlainTextStreamDecoder::new())
        });
    let mut events: Vec<CanonicalEvent> = Vec::new();
    for line in &req.lines {
        events.extend(decoder.push_line(line));
    }
    let result = decoder.finish(&req.stderr);
    Json(json!({
        "ok": true,
        "events": events,
        "result": result,
    }))
}

// MARK: - Helpers

fn slice_window<T>(
    mut items: Vec<T>,
    offset: Option<usize>,
    limit: Option<usize>,
    tail: Option<usize>,
) -> Vec<T> {
    if let Some(t) = tail {
        if items.len() > t {
            let drop_count = items.len() - t;
            items.drain(0..drop_count);
        }
        return items;
    }
    if let Some(off) = offset {
        if off >= items.len() {
            return Vec::new();
        }
        items.drain(0..off);
    }
    if let Some(lim) = limit {
        items.truncate(lim);
    }
    items
}

// MARK: - Unified Agent Session Store

#[derive(Debug, Deserialize)]
struct StoreTitleRequest {
    provider: String,
    session_id: String,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(default)]
    transcript_path: Option<String>,
    #[serde(default)]
    database_path: Option<String>,
}

async fn store_resolve_title(
    State(ctx): State<AppContext>,
    Json(req): Json<StoreTitleRequest>,
) -> Result<Json<Value>, ApiError> {
    let store = Arc::clone(&ctx.agent_core.session_store);
    let resolved = ctx
        .agent_core
        .run_blocking_bounded(move || {
            store.resolve_title(
                &req.provider,
                &req.session_id,
                req.cwd.as_deref(),
                req.transcript_path.as_deref(),
                req.database_path.as_deref(),
            )
        })
        .await?;
    Ok(Json(json!({
        "ok": true,
        "resolved": resolved,
    })))
}

#[derive(Debug, Default, Deserialize)]
struct StoreCodexThreadNamesRequest {
    #[serde(default)]
    index_path: Option<String>,
}

async fn store_codex_thread_names(
    State(ctx): State<AppContext>,
    body: Option<Json<StoreCodexThreadNamesRequest>>,
) -> Result<Json<Value>, ApiError> {
    let index_path = body.and_then(|Json(req)| req.index_path);
    let store = Arc::clone(&ctx.agent_core.session_store);
    let names = ctx
        .agent_core
        .run_blocking_bounded(move || {
            let path = index_path.as_deref().map(Path::new);
            store.codex_thread_names(path)
        })
        .await?;
    Ok(Json(json!({
        "ok": true,
        "names": names,
    })))
}

#[derive(Debug, Default, Deserialize)]
struct StoreThreadTitlesRequest {
    #[serde(default)]
    provider: Option<String>,
    #[serde(default)]
    index_path: Option<String>,
    #[serde(default)]
    state_db_path: Option<String>,
}

async fn store_thread_titles(
    State(ctx): State<AppContext>,
    body: Option<Json<StoreThreadTitlesRequest>>,
) -> Result<Json<Value>, ApiError> {
    let req = body.map(|Json(r)| r).unwrap_or_default();
    let provider = req.provider.unwrap_or_else(|| "codex".to_string());
    let index_path = req.index_path;
    let state_db_path = req.state_db_path;
    let store = Arc::clone(&ctx.agent_core.session_store);
    let titles = ctx
        .agent_core
        .run_blocking_bounded(move || {
            store.thread_titles(
                &provider,
                index_path.as_deref().map(Path::new),
                state_db_path.as_deref().map(Path::new),
            )
        })
        .await?;
    Ok(Json(json!({
        "ok": true,
        "titles": titles,
    })))
}

#[derive(Debug, Deserialize)]
struct StoreAntigravitySummariesRequest {
    #[serde(default)]
    session_ids: Vec<String>,
    #[serde(default)]
    database_path: Option<String>,
    #[serde(default)]
    data_directory: Option<String>,
    #[serde(default)]
    transcript_path: Option<String>,
    #[serde(default)]
    include_all: bool,
}

async fn store_antigravity_summaries(
    State(ctx): State<AppContext>,
    Json(req): Json<StoreAntigravitySummariesRequest>,
) -> Result<Json<Value>, ApiError> {
    let store = Arc::clone(&ctx.agent_core.session_store);
    let db_path = req
        .database_path
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            req.data_directory
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .map(|dir| PathBuf::from(dir).join("conversation_summaries.db"))
        })
        .unwrap_or_else(|| {
            session_store::antigravity_summaries_db_path(req.transcript_path.as_deref(), None)
        });

    if req.include_all {
        let daemon_store = Arc::clone(&ctx.store);
        let data_dir = ctx.config.data_dir.clone();
        let rows = ctx
            .agent_core
            .run_blocking_bounded(move || {
                let raw = store.antigravity_all_summaries(&db_path)?;
                let home = std::env::var("HOME")
                    .ok()
                    .map(PathBuf::from)
                    .unwrap_or_default();
                let exclusion =
                    BotExecutionExclusionFilter::from_store(&daemon_store, &data_dir, &home);
                let mut excluded_ids: HashSet<String> = HashSet::new();
                for row in &raw {
                    if exclusion.matches_antigravity_row(row) {
                        excluded_ids.insert(row.conversation_id.clone());
                    }
                }
                if excluded_ids.is_empty() {
                    return Some(raw);
                }
                Some(
                    raw.into_iter()
                        .filter(|row| {
                            !excluded_ids.contains(&row.conversation_id)
                                && (row.parent_conversation_id.is_empty()
                                    || !excluded_ids.contains(&row.parent_conversation_id))
                        })
                        .collect(),
                )
            })
            .await?;
        return Ok(Json(json!({
            "ok": true,
            "loaded": rows.is_some(),
            "rows": rows.unwrap_or_default(),
        })));
    }

    let ids = req.session_ids;
    let summaries = ctx
        .agent_core
        .run_blocking_bounded(move || store.antigravity_summaries(&ids, &db_path))
        .await?;
    Ok(Json(json!({
        "ok": true,
        "summaries": summaries,
    })))
}

#[derive(Debug, Default, Deserialize)]
struct StoreAntigravityDbPathRequest {
    #[serde(default)]
    transcript_path: Option<String>,
    #[serde(default)]
    home_directory: Option<String>,
    #[serde(default)]
    data_directory: Option<String>,
}

async fn store_antigravity_db_path(
    body: Option<Json<StoreAntigravityDbPathRequest>>,
) -> Result<Json<Value>, ApiError> {
    let req = body.map(|Json(r)| r).unwrap_or_default();
    let path = if let Some(dir) = req.data_directory.as_deref().filter(|s| !s.trim().is_empty()) {
        PathBuf::from(dir).join("conversation_summaries.db")
    } else {
        session_store::antigravity_summaries_db_path(
            req.transcript_path.as_deref(),
            req.home_directory.as_deref().filter(|s| !s.trim().is_empty()),
        )
    };
    Ok(Json(json!({
        "ok": true,
        "path": path.to_string_lossy(),
    })))
}

async fn store_canonical_paths() -> Result<Json<Value>, ApiError> {
    let paths = session_store::canonical_store_paths();
    Ok(Json(json!({
        "ok": true,
        "paths": paths,
    })))
}

#[derive(Debug, Deserialize)]
struct StoreAntigravityStepsRequest {
    database_path: String,
    #[serde(default)]
    steps: Vec<i64>,
}

async fn store_antigravity_steps(
    State(ctx): State<AppContext>,
    Json(req): Json<StoreAntigravityStepsRequest>,
) -> Result<Json<Value>, ApiError> {
    let store = Arc::clone(&ctx.agent_core.session_store);
    let snapshot = ctx
        .agent_core
        .run_blocking_bounded(move || store.antigravity_steps(Path::new(&req.database_path), &req.steps))
        .await?;
    Ok(Json(json!({
        "ok": true,
        "snapshot": snapshot,
    })))
}

#[derive(Debug, Deserialize)]
struct StoreCodexStateRequest {
    action: String,
    session_id: String,
    #[serde(default)]
    state_path: Option<String>,
}

async fn store_codex_state(
    State(ctx): State<AppContext>,
    Json(req): Json<StoreCodexStateRequest>,
) -> Result<Json<Value>, ApiError> {
    let store = Arc::clone(&ctx.agent_core.session_store);
    let action = req.action;
    let session_id = req.session_id;
    let state_path = req.state_path;
    let payload = ctx
        .agent_core
        .run_blocking_bounded(move || {
            let path = state_path.as_deref().filter(|s| !s.is_empty()).map(Path::new);
            match action.as_str() {
                "rollout_path" => json!({
                    "ok": true,
                    "rollout_path": store.codex_rollout_path(&session_id, path),
                }),
                "subagent_metadata" => json!({
                    "ok": true,
                    "metadata": store.codex_subagent_metadata(&session_id, path),
                }),
                "spawn_status" => json!({
                    "ok": true,
                    "status": store.codex_thread_spawn_status(&session_id, path),
                }),
                _ => json!({ "ok": false }),
            }
        })
        .await?;
    Ok(Json(payload))
}

#[derive(Debug, Deserialize)]
struct StoreOpenCodeSessionsRequest {
    #[serde(default)]
    database_path: Option<String>,
    #[serde(default)]
    cwd_normalized: Option<String>,
    #[serde(default)]
    limit: Option<usize>,
}

async fn store_opencode_sessions(
    State(ctx): State<AppContext>,
    Json(req): Json<StoreOpenCodeSessionsRequest>,
) -> Result<Json<Value>, ApiError> {
    let store = Arc::clone(&ctx.agent_core.session_store);
    let daemon_store = Arc::clone(&ctx.store);
    let data_dir = ctx.config.data_dir.clone();
    let rows = ctx
        .agent_core
        .run_blocking_bounded(move || {
            let home = std::env::var("HOME")
                .ok()
                .map(PathBuf::from)
                .unwrap_or_default();
            let exclusion =
                BotExecutionExclusionFilter::from_store(&daemon_store, &data_dir, &home);
            if let Some(ref cwd) = req.cwd_normalized
                && exclusion.is_managed_bot_path(cwd)
            {
                return Some(Vec::new());
            }
            let db_path = req
                .database_path
                .as_deref()
                .filter(|s| !s.is_empty())
                .map(Path::new);
            let raw = store.opencode_sessions(db_path, req.cwd_normalized.as_deref(), None)?;
            let mut filtered: Vec<_> = raw
                .into_iter()
                .filter(|row| {
                    !exclusion.matches(&row.id, &row.directory, &row.transcript_path, &row.title)
                })
                .collect();
            if let Some(lim) = req.limit
                && filtered.len() > lim
            {
                filtered.truncate(lim);
            }
            Some(filtered)
        })
        .await?;
    Ok(Json(json!({
        "ok": true,
        "loaded": rows.is_some(),
        "rows": rows.unwrap_or_default(),
    })))
}

#[derive(Debug, Deserialize)]
struct StoreOpenCodeHasPartsRequest {
    #[serde(default)]
    database_path: Option<String>,
    session_id: String,
}

async fn store_opencode_has_parts(
    State(ctx): State<AppContext>,
    Json(req): Json<StoreOpenCodeHasPartsRequest>,
) -> Result<Json<Value>, ApiError> {
    let store = Arc::clone(&ctx.agent_core.session_store);
    let has_parts = ctx
        .agent_core
        .run_blocking_bounded(move || {
            let db_path = req
                .database_path
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .map(Path::new);
            store.opencode_has_any_part(db_path, &req.session_id)
        })
        .await?;
    Ok(Json(json!({
        "ok": true,
        "has_parts": has_parts,
    })))
}

#[derive(Debug, Deserialize)]
struct StoreOpenCodeActiveLookupRequest {
    cwd: String,
    #[serde(default)]
    database_path: Option<String>,
    #[serde(default)]
    after_epoch_ms: Option<i64>,
    #[serde(default)]
    message_limit: Option<usize>,
}

async fn store_opencode_active_lookup(
    State(ctx): State<AppContext>,
    Json(req): Json<StoreOpenCodeActiveLookupRequest>,
) -> Result<Json<Value>, ApiError> {
    let store = Arc::clone(&ctx.agent_core.session_store);
    let session = ctx
        .agent_core
        .run_blocking_bounded(move || {
            let db_path = req
                .database_path
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .map(Path::new);
            store.opencode_find_active_session(
                db_path,
                &req.cwd,
                req.after_epoch_ms,
                req.message_limit.unwrap_or(200),
            )
        })
        .await?;
    Ok(Json(json!({
        "ok": true,
        "session": session,
    })))
}

async fn store_watch_roots() -> Result<Json<Value>, ApiError> {
    let home = std::env::var("HOME")
        .ok()
        .map(PathBuf::from)
        .unwrap_or_default();
    let roots = project_catalog::provider_watch_roots(&home);
    Ok(Json(json!({
        "ok": true,
        "roots": roots,
    })))
}

#[derive(Debug, Default, Deserialize)]
struct UsageBotSessionsRequest {
    #[serde(default)]
    database_path: Option<String>,
}

async fn usage_bot_sessions(State(ctx): State<AppContext>) -> Result<Json<Value>, ApiError> {
    let store = Arc::clone(&ctx.store);
    let sessions = ctx
        .agent_core
        .run_blocking_bounded(move || store.list_bot_token_usage_sessions())
        .await?
        .map_err(|e| ApiError::internal(format!("failed to load bot token usage: {e}")))?;
    Ok(Json(json!({
        "ok": true,
        "sessions": sessions,
    })))
}

async fn usage_bot_sessions_post(
    State(ctx): State<AppContext>,
    body: Option<Json<UsageBotSessionsRequest>>,
) -> Result<Json<Value>, ApiError> {
    let db_path = body.and_then(|Json(r)| r.database_path).filter(|s| !s.trim().is_empty());
    let store = Arc::clone(&ctx.store);
    let sessions = ctx
        .agent_core
        .run_blocking_bounded(move || {
            if let Some(ref p) = db_path {
                adeck_daemon_core::StateStore::list_bot_token_usage_sessions_at(Path::new(p))
            } else {
                store.list_bot_token_usage_sessions()
            }
        })
        .await?
        .map_err(|e| ApiError::internal(format!("failed to load bot token usage: {e}")))?;
    Ok(Json(json!({
        "ok": true,
        "sessions": sessions,
    })))
}

#[derive(Debug, Default, Deserialize)]
struct QuerySessionsCatalogRequest {
    #[serde(default)]
    provider: Option<String>,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(default)]
    limit: Option<usize>,
    #[serde(default)]
    after_epoch_secs: Option<f64>,
}

async fn query_sessions_catalog(
    State(ctx): State<AppContext>,
    body: Option<Json<QuerySessionsCatalogRequest>>,
) -> Result<Json<Value>, ApiError> {
    let req = body.map(|Json(r)| r).unwrap_or_default();
    let store = Arc::clone(&ctx.agent_core.session_store);
    let daemon_store = Arc::clone(&ctx.store);
    let data_dir = ctx.config.data_dir.clone();
    let sessions = ctx
        .agent_core
        .run_blocking_bounded(move || {
            let home = std::env::var("HOME")
                .ok()
                .map(PathBuf::from)
                .unwrap_or_default();
            let exclusion =
                BotExecutionExclusionFilter::from_store(&daemon_store, &data_dir, &home);
            project_catalog::scan_provider_sessions_filtered(
                &home,
                req.provider.as_deref(),
                req.cwd.as_deref(),
                req.limit,
                req.after_epoch_secs,
                &store,
                Some(exclusion.as_matcher()),
            )
        })
        .await?;
    Ok(Json(json!({
        "ok": true,
        "sessions": sessions,
    })))
}

async fn get_remote_scan_script() -> Result<Json<Value>, ApiError> {
    Ok(Json(json!({
        "ok": true,
        "script": project_catalog::REMOTE_SSH_SESSION_SCAN_SCRIPT,
    })))
}

#[derive(Debug, Deserialize)]
struct DeleteSessionItem {
    #[serde(default)]
    agent: String,
    #[serde(default)]
    session_id: String,
    #[serde(default)]
    transcript_path: String,
}

#[derive(Debug, Deserialize)]
struct DeleteSessionsRequest {
    #[serde(default)]
    items: Vec<DeleteSessionItem>,
}

/// Evicts parse/incremental/store caches in AdeckDaemon for deleted transcripts,
/// records session deletion tombstones so SQLite-backed providers (Antigravity,
/// OpenCode) never resurrect deleted items, and deletes standalone files on disk.
async fn delete_sessions(
    State(ctx): State<AppContext>,
    Json(req): Json<DeleteSessionsRequest>,
) -> Result<Json<Value>, ApiError> {
    let mut tombstones: Vec<(String, String)> = Vec::new();
    let mut paths_to_evict: Vec<String> = Vec::new();
    let mut files_to_remove: Vec<PathBuf> = Vec::new();
    let mut deleted_session_ids: Vec<String> = Vec::new();

    for item in req.items {
        let normalized = adeck_agent_core::session_store::normalize_provider(&item.agent);
        let canonical = if !normalized.is_empty() {
            normalized.to_string()
        } else {
            item.agent.trim().to_ascii_lowercase()
        };
        let sid = item.session_id.trim().to_string();
        if !canonical.is_empty() && !sid.is_empty() {
            tombstones.push((canonical.clone(), sid.clone()));
            deleted_session_ids.push(sid);
        }
        let raw_path = item.transcript_path.trim();
        if !raw_path.is_empty() {
            paths_to_evict.push(raw_path.to_string());
            if !raw_path.contains('#') {
                let pb = PathBuf::from(raw_path);
                files_to_remove.push(pb.clone());
                // Antigravity stores sibling `transcript.jsonl` and `transcript_full.jsonl`
                // logs; remove both regardless of which one is referenced.
                let companion_name = match pb.file_name().and_then(|n| n.to_str()) {
                    Some("transcript.jsonl") => Some("transcript_full.jsonl"),
                    Some("transcript_full.jsonl") => Some("transcript.jsonl"),
                    _ => None,
                };
                if let Some(companion) = companion_name {
                    let companion_pb = pb.with_file_name(companion);
                    paths_to_evict.push(companion_pb.to_string_lossy().to_string());
                    files_to_remove.push(companion_pb);
                }
            }
        }
    }

    ctx.agent_core
        .session_store
        .mark_sessions_deleted(&tombstones);

    let mut evicted = 0usize;
    {
        let mut parse_cache = ctx.agent_core.cache.lock().await;
        for path in &paths_to_evict {
            evicted += parse_cache.remove_matching_path(path);
        }
    }
    {
        let mut state_cache = ctx.agent_core.session_states.lock().await;
        for path in &paths_to_evict {
            evicted += state_cache.remove_matching_path(path);
        }
    }

    let removed_files = ctx
        .agent_core
        .run_blocking_bounded(move || {
            let mut count = 0usize;
            for path in files_to_remove {
                if path.exists() && std::fs::remove_file(&path).is_ok() {
                    count += 1;
                }
            }
            count
        })
        .await?;

    Ok(Json(json!({
        "ok": true,
        "deleted_session_ids": deleted_session_ids,
        "evicted_cache_entries": evicted,
        "removed_files": removed_files,
    })))
}

fn stable_fnv1a64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

// MARK: - Turn Completion, Subagent Disk State & Live Transcript Tail Stream

const TAIL_STREAM_ACTIVE_POLL: Duration = Duration::from_millis(25);
const TAIL_STREAM_IDLE_POLL: Duration = Duration::from_millis(250);
const TAIL_STREAM_ACTIVE_WINDOW: Duration = Duration::from_secs(2);
const MAX_TAIL_LINE_BYTES_CAP: usize = 16 * 1024 * 1024;

#[derive(Debug, Deserialize)]
struct TurnCompletionRequest {
    source: String,
    #[serde(default)]
    session_id: Option<String>,
    #[serde(default)]
    transcript_path: Option<String>,
    #[serde(default)]
    tail: Option<String>,
    #[serde(default)]
    include_activity: Option<bool>,
}

async fn query_turn_completion(
    State(ctx): State<AppContext>,
    Json(req): Json<TurnCompletionRequest>,
) -> Result<Json<Value>, ApiError> {
    let source = req.source;
    let _session_id = req.session_id;
    let transcript_path = req.transcript_path.filter(|s| !s.trim().is_empty());
    let tail = req.tail;
    let include_activity = req.include_activity.unwrap_or(false);

    let result = ctx
        .agent_core
        .run_blocking_bounded(move || {
            let path = transcript_path.as_deref().map(Path::new);
            turn_state::latest_turn_completion(&source, path, tail.as_deref(), include_activity)
        })
        .await?;

    Ok(Json(json!({
        "ok": true,
        "completion": result.completion,
        "activity_secs": result.activity_secs,
    })))
}

#[derive(Debug, Deserialize)]
struct CodexLatestTurnEventRequest {
    path: String,
    #[serde(default)]
    max_line_bytes: Option<usize>,
}

async fn query_codex_latest_turn_event(
    State(ctx): State<AppContext>,
    Json(req): Json<CodexLatestTurnEventRequest>,
) -> Result<Json<Value>, ApiError> {
    if req.path.trim().is_empty() {
        return Err(ApiError::bad_request("path is required"));
    }
    let path = req.path;
    let max_line_bytes = req
        .max_line_bytes
        .unwrap_or(1024 * 1024)
        .clamp(1, MAX_TAIL_LINE_BYTES_CAP);

    let event = ctx
        .agent_core
        .run_blocking_bounded(move || {
            turn_state::codex_rollout_latest_turn_event_at_path(Path::new(&path), max_line_bytes)
        })
        .await?;

    Ok(Json(json!({
        "ok": true,
        "event": event,
    })))
}

#[derive(Debug, Deserialize)]
struct ClaudeSubagentDiskStateRequest {
    transcript_path: String,
    agent_id: String,
}

async fn query_claude_subagent_disk_state(
    State(ctx): State<AppContext>,
    Json(req): Json<ClaudeSubagentDiskStateRequest>,
) -> Result<Json<Value>, ApiError> {
    let path = req.transcript_path;
    let agent_id = req.agent_id;

    let state = ctx
        .agent_core
        .run_blocking_bounded(move || {
            turn_state::claude_subagent_disk_state(Path::new(&path), &agent_id)
        })
        .await?;

    Ok(Json(json!({
        "ok": true,
        "state": state.state,
        "last_modified_secs": state.last_modified_secs,
    })))
}

#[derive(Debug, Deserialize)]
struct ScanTranscriptTailRequest {
    #[serde(default)]
    path: Option<String>,
    #[serde(default)]
    tail_bytes: Option<u64>,
    #[serde(default)]
    content_base64: Option<String>,
    #[serde(default)]
    text: Option<String>,
    #[serde(default)]
    max_line_bytes: Option<usize>,
}

async fn scan_transcript_tail(
    State(ctx): State<AppContext>,
    Json(req): Json<ScanTranscriptTailRequest>,
) -> Result<Json<Value>, ApiError> {
    let max_line_bytes = req
        .max_line_bytes
        .unwrap_or(turn_state::DEFAULT_MAX_LINE_BYTES)
        .clamp(1, MAX_TAIL_LINE_BYTES_CAP);

    let scanned = if let Some(path_str) = req.path.filter(|s| !s.trim().is_empty()) {
        let tail_bytes = req.tail_bytes.unwrap_or(65_536);
        let p = PathBuf::from(path_str);
        ctx.agent_core
            .run_blocking_bounded(move || {
                turn_state::scan_jsonl_file_tail(&p, tail_bytes, max_line_bytes).unwrap_or_else(
                    || turn_state::ScanLinesResult {
                        delta: Default::default(),
                        trailing_fragment: Vec::new(),
                    },
                )
            })
            .await?
    } else {
        let bytes = if let Some(b64) = req.content_base64 {
            base64::engine::general_purpose::STANDARD
                .decode(b64.as_bytes())
                .map_err(|e| ApiError::bad_request(format!("invalid content_base64: {e}")))?
        } else if let Some(text) = req.text {
            text.into_bytes()
        } else {
            Vec::new()
        };
        ctx.agent_core
            .run_blocking_bounded(move || turn_state::scan_jsonl_bytes(&bytes, max_line_bytes))
            .await?
    };

    let trailing_b64 =
        base64::engine::general_purpose::STANDARD.encode(&scanned.trailing_fragment);

    Ok(Json(json!({
        "ok": true,
        "delta": scanned.delta,
        "trailing_fragment_base64": trailing_b64,
    })))
}

#[derive(Debug, Deserialize)]
struct TranscriptTailStreamQuery {
    session_id: String,
    path: String,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    detects_existing_turn_event: Option<bool>,
    #[serde(default)]
    max_line_bytes: Option<usize>,
}

/// Event-driven SSE stream owned by `adeck-daemon` that watches a JSONL
/// transcript from EOF and emits canonical `tail_delta` events as new lines are
/// appended (including immediate `tail_ready` handshake and initial EOF
/// lifecycle recovery for Codex/TraeCLI, Cursor, and Antigravity interrupts).
async fn stream_transcript_tail(
    State(ctx): State<AppContext>,
    Query(q): Query<TranscriptTailStreamQuery>,
) -> Result<Sse<impl tokio_stream::Stream<Item = Result<SseEvent, Infallible>>>, ApiError> {
    if q.path.trim().is_empty() {
        return Err(ApiError::bad_request("path is required"));
    }
    let session_id = q.session_id;
    let path = PathBuf::from(&q.path);
    let source = q.source.filter(|s| !s.trim().is_empty());
    let detects_existing = q.detects_existing_turn_event.unwrap_or(false);
    let max_line_bytes = q
        .max_line_bytes
        .unwrap_or(turn_state::DEFAULT_MAX_LINE_BYTES)
        .clamp(1, MAX_TAIL_LINE_BYTES_CAP);

    // Attach synchronously before returning the SSE response so EOF offset is
    // captured before `tail_ready` reaches the subscriber.
    let (tailer, initial_delta) = ctx
        .agent_core
        .run_blocking_bounded(move || {
            JsonlFileTailer::attach(path, source, detects_existing, max_line_bytes)
        })
        .await?;

    let is_open = tailer.is_open();
    let (tx, rx) = mpsc::channel::<Result<SseEvent, Infallible>>(64);

    let ready_payload = json!({
        "ok": true,
        "session_id": session_id,
        "is_open": is_open,
    });
    let _ = tx
        .send(Ok(SseEvent::default()
            .event("tail_ready")
            .data(ready_payload.to_string())))
        .await;

    if let Some(delta) = initial_delta {
        let payload = json!({
            "session_id": session_id,
            "delta": delta,
        });
        let _ = tx
            .send(Ok(SseEvent::default()
                .event("tail_delta")
                .data(payload.to_string())))
            .await;
    }

    let tailer_arc = Arc::new(Mutex::new(tailer));
    let session_id_w = session_id.clone();
    tokio::spawn(async move {
        let mut last_activity = Instant::now();
        loop {
            let sleep_dur = if last_activity.elapsed() < TAIL_STREAM_ACTIVE_WINDOW {
                TAIL_STREAM_ACTIVE_POLL
            } else {
                TAIL_STREAM_IDLE_POLL
            };
            tokio::select! {
                _ = tx.closed() => break,
                _ = tokio::time::sleep(sleep_dur) => {}
            }
            if tx.is_closed() {
                break;
            }

            let tailer_c = Arc::clone(&tailer_arc);
            let polled = tokio::task::spawn_blocking(move || {
                let mut t = tailer_c.blocking_lock();
                let before_offset = t.offset();
                let before_open = t.is_open();
                let delta = t.poll_delta();
                let changed = delta.is_some()
                    || t.offset() != before_offset
                    || t.is_open() != before_open
                    || t.has_pending_fragment();
                (delta, changed)
            })
            .await;

            match polled {
                Ok((Some(delta), _)) => {
                    last_activity = Instant::now();
                    let payload = json!({
                        "session_id": session_id_w,
                        "delta": delta,
                    });
                    if tx
                        .send(Ok(SseEvent::default()
                            .event("tail_delta")
                            .data(payload.to_string())))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                Ok((None, true)) => {
                    last_activity = Instant::now();
                }
                Ok((None, false)) => {}
                Err(_) => break,
            }
        }
    });

    Ok(Sse::new(ReceiverStream::new(rx)).keep_alive(
        KeepAlive::new()
            .interval(Duration::from_secs(15))
            .text("ping"),
    ))
}

/// Cached incremental transcript snapshot returned by `AgentCoreService` for
/// daemon-internal consumers (such as Bot session enrichment).
#[derive(Debug, Clone)]
pub(crate) struct TranscriptSnapshot {
    pub messages: Vec<adeck_agent_core::TranscriptMessage>,
    pub tools: Vec<ToolUseRecord>,
    pub diffs: Vec<CodeDiffRecord>,
    pub checklist: Option<SessionChecklist>,
}

/// Request parameters for native local `agents.detail` resolution inside `adeck-daemon`.
#[derive(Debug, Clone)]
pub struct LocalAgentDetailRequest {
    pub session_id: String,
    pub source: Option<String>,
    pub cwd: Option<String>,
    pub transcript_path: Option<String>,
    pub max_turns: Option<usize>,
    pub before_turn_index: Option<usize>,
    pub is_encrypted_device_rpc: bool,
}

/// Request parameters for machine-wide lightweight historical session discovery.
#[derive(Debug, Clone, Default)]
pub struct LocalHistoryIndexRequest {
    pub max_total: Option<usize>,
    pub limit_per_dir: Option<usize>,
    pub known_signature: Option<i64>,
}

/// Authoritative filter identifying CLI sessions produced by AdeckDaemon Bot
/// executions so they are excluded from interactive Agent History Sessions.
#[derive(Debug, Clone, Default)]
pub(crate) struct BotExecutionExclusionFilter {
    matcher: project_catalog::BotExecutionExclusionMatcher,
}

impl BotExecutionExclusionFilter {
    pub(crate) fn from_store(
        store: &adeck_daemon_core::StateStore,
        data_dir: &Path,
        home_dir: &Path,
    ) -> Self {
        let bot_cli_session_ids = store
            .list_bot_execution_cli_session_ids()
            .unwrap_or_default();
        Self {
            matcher: project_catalog::BotExecutionExclusionMatcher::new(
                bot_cli_session_ids,
                data_dir,
                home_dir,
            ),
        }
    }

    pub(crate) fn as_matcher(&self) -> &project_catalog::BotExecutionExclusionMatcher {
        &self.matcher
    }

    pub(crate) fn is_managed_bot_path(&self, raw: &str) -> bool {
        self.matcher.is_managed_bot_path(raw)
    }

    pub(crate) fn matches(
        &self,
        session_id: &str,
        workspace_path: &str,
        transcript_path: &str,
        title: &str,
    ) -> bool {
        self.matcher
            .matches(session_id, workspace_path, transcript_path, title)
    }

    pub(crate) fn matches_antigravity_row(
        &self,
        row: &adeck_agent_core::session_store::AntigravitySummaryRow,
    ) -> bool {
        self.matcher.matches_antigravity_row(row)
    }
}

fn truncate_chars(input: &str, max_chars: usize) -> String {
    let mut out = String::new();
    for (idx, ch) in input.chars().enumerate() {
        if idx >= max_chars {
            out.push('…');
            break;
        }
        out.push(ch);
    }
    out
}

fn is_safe_requested_transcript_path(raw: &str, home_dir: &Path, data_dir: &Path) -> bool {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.contains('\0') || trimmed.contains("..") {
        return false;
    }
    let file_part = match trimmed.split_once('#') {
        Some((db_part, _)) => db_part,
        None => trimmed,
    };
    let path = Path::new(file_part);
    if !path.is_absolute() || !path.is_file() {
        return false;
    }
    let Ok(canon) = std::fs::canonicalize(path) else {
        return false;
    };
    let home_ok = std::fs::canonicalize(home_dir)
        .map(|h| canon.starts_with(&h))
        .unwrap_or_else(|_| canon.starts_with(home_dir));
    let data_ok = std::fs::canonicalize(data_dir)
        .map(|d| canon.starts_with(&d))
        .unwrap_or_else(|_| canon.starts_with(data_dir));
    home_ok || data_ok
}

fn is_local_transcript_available(path: &str) -> bool {
    let trimmed = path.trim();
    if trimmed.is_empty() {
        return false;
    }
    let file_part = match trimmed.split_once('#') {
        Some((db_part, _)) => db_part,
        None => trimmed,
    };
    Path::new(file_part).is_file()
}

fn is_synthetic_session_id(id: &str) -> bool {
    let trimmed = id.trim();
    trimmed.is_empty() || trimmed.starts_with("osc7501:") || trimmed.starts_with("live:")
}

fn extract_live_tail_from_mounted_agent(agent: &Value) -> Vec<LiveTailMessage> {
    let mut out = Vec::new();
    if let Some(arr) = agent.get("messages").and_then(Value::as_array) {
        for item in arr {
            let is_user = item
                .get("is_user")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            if let Some(text) = item.get("text").and_then(Value::as_str)
                && !text.trim().is_empty()
            {
                out.push(LiveTailMessage {
                    is_user,
                    text: text.to_string(),
                });
            }
        }
    }
    if !out.is_empty() {
        return out;
    }
    if let Some(prompt) = agent.get("last_user_prompt").and_then(Value::as_str)
        && !prompt.trim().is_empty()
    {
        out.push(LiveTailMessage {
            is_user: true,
            text: prompt.to_string(),
        });
    }
    if let Some(reply) = agent.get("last_assistant_message").and_then(Value::as_str)
        && !reply.trim().is_empty()
    {
        out.push(LiveTailMessage {
            is_user: false,
            text: reply.to_string(),
        });
    }
    out
}

#[allow(clippy::too_many_arguments)]
fn resolve_local_agent_transcript_path(
    req_session_id: &str,
    source: Option<&str>,
    cwd: Option<&str>,
    explicit_transcript: Option<&str>,
    explicit_provider_sid: Option<&str>,
    live_pids: &[u32],
    data_dir: &Path,
    home_dir: &Path,
    store: &AgentSessionStore,
) -> Option<(String, String)> {
    resolve_local_agent_transcript_path_with_pid_inspector(
        req_session_id,
        source,
        cwd,
        explicit_transcript,
        explicit_provider_sid,
        live_pids,
        data_dir,
        home_dir,
        store,
        process_argv::extract_invocation_for_pid,
    )
}

#[allow(clippy::too_many_arguments)]
fn resolve_local_agent_transcript_path_with_pid_inspector<F>(
    req_session_id: &str,
    source: Option<&str>,
    cwd: Option<&str>,
    explicit_transcript: Option<&str>,
    explicit_provider_sid: Option<&str>,
    live_pids: &[u32],
    data_dir: &Path,
    home_dir: &Path,
    store: &AgentSessionStore,
    inspect_pid: F,
) -> Option<(String, String)>
where
    F: Fn(u32) -> Option<ExtractedAgentInvocation>,
{
    let canonical_source = source
        .map(transcript_paths::canonical_transcript_provider)
        .filter(|s| !s.is_empty());

    // 1. Explicit transcript path already known for this session.
    if let Some(tp) = explicit_transcript
        && is_local_transcript_available(tp)
        && let Some(ref agent) = canonical_source
    {
        return Some((agent.clone(), tp.to_string()));
    }

    // 2. Explicit provider session ID (from hooks or pre-restart metadata).
    if let Some(provider_sid) = explicit_provider_sid
        && !is_synthetic_session_id(provider_sid)
        && let Some(ref agent) = canonical_source
        && let Some(found) = transcript_paths::locate_underlying_cli_transcript(
            agent,
            provider_sid,
            cwd,
            data_dir,
            home_dir,
        )
    {
        return Some((agent.clone(), found));
    }

    // 3. Live local process argv (`--resume <id>` or explicit `--continue` / `resume --last`).
    // Never fall back to startup `--resume <old-id>` argv once hooks have already reported a
    // real active `explicit_provider_sid` (e.g. a brand-new conversation created via `/clear`
    // whose transcript file has not been flushed to disk yet).
    if explicit_provider_sid.is_none_or(is_synthetic_session_id) {
        for &pid in live_pids {
            let Some(inv) = inspect_pid(pid) else {
                continue;
            };
            let inv_agent = transcript_paths::canonical_transcript_provider(&inv.agent_id);
            if let Some(ref expected) = canonical_source
                && !inv_agent.is_empty()
                && inv_agent != *expected
            {
                continue;
            }
            let target_agent = if !inv_agent.is_empty() {
                inv_agent
            } else {
                canonical_source.clone().unwrap_or_default()
            };
            if target_agent.is_empty() {
                continue;
            }
            if let Some(ref resumed_id) = inv.session_id_from_argv
                && !is_synthetic_session_id(resumed_id)
                && let Some(found) = transcript_paths::locate_underlying_cli_transcript(
                    &target_agent,
                    resumed_id,
                    cwd,
                    data_dir,
                    home_dir,
                )
            {
                return Some((target_agent, found));
            }
            if inv.resumes_latest_session
                && let Some(ws) = cwd.filter(|s| !s.is_empty())
                && let Some((_sid, found)) = transcript_paths::locate_latest_cli_transcript(
                    &target_agent,
                    ws,
                    home_dir,
                    store,
                )
            {
                return Some((target_agent, found));
            }
        }
    }

    // 4. Direct non-synthetic session ID lookup (historical sessions or hook session IDs).
    if !is_synthetic_session_id(req_session_id)
        && let Some(ref agent) = canonical_source
        && let Some(found) = transcript_paths::locate_underlying_cli_transcript(
            agent,
            req_session_id,
            cwd,
            data_dir,
            home_dir,
        )
    {
        return Some((agent.clone(), found));
    }

    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use adeck_daemon_core::EngineConfig;
    use tokio::net::TcpListener;

    async fn spawn_authenticated_test_server() -> (String, String, PathBuf) {
        let dir = std::env::temp_dir().join(format!(
            "adeck-daemon-agent-api-test-{}-{}",
            std::process::id(),
            Uuid::new_v4()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let cfg = EngineConfig::with_data_dir(dir.clone(), None, "claude".to_string());
        let ctx = AppContext::initialize(cfg).unwrap();
        let token = "test-loopback-secret-token".to_string();
        let app = crate::api::build_authenticated_tcp_router(ctx, token.clone());
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        (format!("http://{addr}"), token, dir)
    }

    #[tokio::test]
    async fn tcp_auth_and_minimal_payload_session_query_roundtrip() {
        let (base_url, token, dir) = spawn_authenticated_test_server().await;
        let client = reqwest::Client::new();

        // 1. Health is reachable without auth; agent-core requires Bearer token.
        let health = client.get(format!("{base_url}/v1/health")).send().await.unwrap();
        assert_eq!(health.status(), reqwest::StatusCode::OK);

        let unauth = client
            .get(format!("{base_url}/v1/agent-core/manifest"))
            .send()
            .await
            .unwrap();
        assert_eq!(unauth.status(), reqwest::StatusCode::UNAUTHORIZED);

        // 2. Manifest returns ETag and supports If-None-Match 304.
        let manifest_resp = client
            .get(format!("{base_url}/v1/agent-core/manifest"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap();
        assert_eq!(manifest_resp.status(), reqwest::StatusCode::OK);
        let etag = manifest_resp
            .headers()
            .get("etag")
            .unwrap()
            .to_str()
            .unwrap()
            .to_string();
        let not_mod = client
            .get(format!("{base_url}/v1/agent-core/manifest"))
            .bearer_auth(&token)
            .header("if-none-match", &etag)
            .send()
            .await
            .unwrap();
        assert_eq!(not_mod.status(), reqwest::StatusCode::NOT_MODIFIED);

        // 3. Create a Claude transcript and test minimal payload + ETag + pagination + coalescing.
        let transcript = dir.join("claude-session.jsonl");
        std::fs::write(
            &transcript,
            concat!(
                r#"{"type":"user","uuid":"u1","timestamp":"2026-04-01T10:00:00Z","message":{"role":"user","content":"Inspect files"}}"#,
                "\n",
                r#"{"type":"assistant","timestamp":"2026-04-01T10:00:01Z","message":{"id":"m1","model":"claude-sonnet-5","usage":{"input_tokens":120,"output_tokens":30},"content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/a.rs"}},{"type":"tool_use","id":"t2","name":"Edit","input":{"file_path":"/a.rs","old_string":"a","new_string":"b"}}]}}"#,
                "\n",
                r#"{"type":"user","timestamp":"2026-04-01T10:00:02Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"huge output"},{"type":"tool_result","tool_use_id":"t2","content":"ok"}]}}"#,
                "\n"
            ),
        )
        .unwrap();

        // Request ONLY title + usage (tools/diffs/messages MUST be absent).
        let minimal: Value = client
            .post(format!("{base_url}/v1/agent-core/session/query"))
            .bearer_auth(&token)
            .json(&json!({
                "agent_id": "claude",
                "path": transcript.to_string_lossy(),
                "fields": ["title", "usage"],
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(minimal["title"], "Inspect files");
        assert_eq!(minimal["usage"]["input_tokens"], 120);
        assert!(minimal.get("tools").is_none());
        assert!(minimal.get("diffs").is_none());
        let sess_etag = minimal["etag"].as_str().unwrap().to_string();

        // Re-query with if_none_match -> not_modified: true with zero fields!
        let cached: Value = client
            .post(format!("{base_url}/v1/agent-core/session/query"))
            .bearer_auth(&token)
            .json(&json!({
                "agent_id": "claude",
                "path": transcript.to_string_lossy(),
                "fields": ["title", "usage"],
                "if_none_match": sess_etag,
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(cached["not_modified"], true);
        assert!(cached.get("title").is_none());

        // Request tools with tail=1 and include_tool_output=false.
        let tools_res: Value = client
            .post(format!("{base_url}/v1/agent-core/session/query"))
            .bearer_auth(&token)
            .json(&json!({
                "agent_id": "claude",
                "path": transcript.to_string_lossy(),
                "fields": ["tools", "diffs"],
                "tail": 1,
                "include_tool_output": false,
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(tools_res["tools_total"], 2);
        assert_eq!(tools_res["tools"].as_array().unwrap().len(), 1);
        assert!(tools_res["tools"][0].get("output").is_none());
        assert_eq!(tools_res["diffs_total"], 1);

        // 4. Batch query + concurrent in-flight coalescing.
        let batch_fut1 = client
            .post(format!("{base_url}/v1/agent-core/sessions/batch"))
            .bearer_auth(&token)
            .json(&json!({
                "fields": ["title", "usage"],
                "items": [
                    { "key": "s1", "agent_id": "claude", "path": transcript.to_string_lossy() },
                    { "key": "s2", "agent_id": "claude", "path": transcript.to_string_lossy() },
                ]
            }))
            .send();
        let batch_fut2 = client
            .post(format!("{base_url}/v1/agent-core/sessions/batch"))
            .bearer_auth(&token)
            .json(&json!({
                "fields": ["title", "usage"],
                "items": [
                    { "key": "s1", "agent_id": "claude", "path": transcript.to_string_lossy() },
                ]
            }))
            .send();
        let (r1, r2) = tokio::join!(batch_fut1, batch_fut2);
        let b1: Value = r1.unwrap().json().await.unwrap();
        let b2: Value = r2.unwrap().json().await.unwrap();
        assert_eq!(b1["results"].as_array().unwrap().len(), 2);
        assert_eq!(b2["results"][0]["title"], "Inspect files");

        // 5. Stateful streaming decoder roundtrip (Cursor tool_call + thinking).
        let created: Value = client
            .post(format!("{base_url}/v1/agent-core/stream/decoders"))
            .bearer_auth(&token)
            .json(&json!({ "agent_id": "cursor" }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let dec_id = created["decoder_id"].as_str().unwrap();
        let pushed: Value = client
            .post(format!("{base_url}/v1/agent-core/stream/decoders/{dec_id}/lines"))
            .bearer_auth(&token)
            .json(&json!({
                "lines": [
                    r#"{"type":"thinking","subtype":"delta","text":"Planning fix"}"#,
                    r#"{"type":"tool_call","subtype":"started","call_id":"c1","tool_call":{"readToolCall":{"args":{"path":"a.rs"}}}}"#,
                    r#"{"type":"assistant","message":{"content":[{"type":"text","text":"Done"}]}}"#,
                ]
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert!(!pushed["events"].as_array().unwrap().is_empty());
        let finished: Value = client
            .post(format!("{base_url}/v1/agent-core/stream/decoders/{dec_id}/finish"))
            .bearer_auth(&token)
            .json(&json!({ "stderr": "" }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(finished["result"]["reply"], "Done");
        assert!(!finished["result"]["activities"].as_array().unwrap().is_empty());

        // 6. Lazy single-tool output fetch + has_output flag + incremental after_revision delta.
        assert_eq!(tools_res["tools"][0]["has_output"], true);
        let first_tool_id = tools_res["tools"][0]["id"].as_str().unwrap().to_string();
        let rev_before = tools_res["revision"].as_u64().unwrap();
        let lazy_out: Value = client
            .post(format!("{base_url}/v1/agent-core/session/tool-output"))
            .bearer_auth(&token)
            .json(&json!({
                "agent_id": "claude",
                "path": transcript.to_string_lossy(),
                "tool_id": first_tool_id,
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(lazy_out["ok"], true);
        assert!(lazy_out["output"].as_str().is_some_and(|s| !s.is_empty()));

        // Append a new tool_use line and request an incremental delta with after_revision.
        {
            use std::io::Write;
            let mut f = std::fs::OpenOptions::new()
                .append(true)
                .open(&transcript)
                .unwrap();
            writeln!(
                f,
                r#"{{"type":"assistant","uuid":"a3","timestamp":"2026-01-01T00:00:05Z","message":{{"role":"assistant","content":[{{"type":"tool_use","id":"tool-delta-1","name":"Bash","input":{{"command":"echo hi"}}}}]}}}}"#
            )
            .unwrap();
            f.flush().unwrap();
        }
        let delta_res: Value = client
            .post(format!("{base_url}/v1/agent-core/session/query"))
            .bearer_auth(&token)
            .json(&json!({
                "agent_id": "claude",
                "path": transcript.to_string_lossy(),
                "fields": ["tools"],
                "after_revision": rev_before,
                "include_tool_output": false,
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(delta_res["is_delta"], true);
        assert_eq!(delta_res["tools_total"], 3);
        let delta_tools = delta_res["tools"].as_array().unwrap();
        assert_eq!(delta_tools.len(), 1);
        assert_eq!(delta_tools[0]["id"], "tool-delta-1");

        // 7. Batch CWD scan roundtrip.
        let rollout1 = dir.join("rollout-1.jsonl");
        let rollout2 = dir.join("rollout-2.jsonl");
        std::fs::write(
            &rollout1,
            "{\"type\":\"session_meta\",\"payload\":{\"cwd\":\"/tmp/ws-one\"}}\n",
        )
        .unwrap();
        std::fs::write(
            &rollout2,
            "{\"type\":\"session_meta\",\"payload\":{\"cwd\":\"/tmp/ws-two\"}}\n",
        )
        .unwrap();
        let cwd_batch: Value = client
            .post(format!("{base_url}/v1/agent-core/cwd/scan-batch"))
            .bearer_auth(&token)
            .json(&json!({
                "paths": [
                    rollout1.to_string_lossy(),
                    rollout2.to_string_lossy(),
                ]
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(
            cwd_batch["results"][rollout1.to_string_lossy().as_ref()],
            "/tmp/ws-one"
        );
        assert_eq!(
            cwd_batch["results"][rollout2.to_string_lossy().as_ref()],
            "/tmp/ws-two"
        );

        // 8. Live SSE session stream: receives session_snapshot, then session_delta on disk append.
        let mut sse_resp = client
            .get(format!("{base_url}/v1/agent-core/session/stream"))
            .bearer_auth(&token)
            .query(&[
                ("agent_id", "claude"),
                ("path", transcript.to_string_lossy().as_ref()),
                ("include_tool_output", "false"),
            ])
            .send()
            .await
            .unwrap();
        assert_eq!(sse_resp.status(), reqwest::StatusCode::OK);

        let mut buf = String::new();
        let mut saw_snapshot = false;
        let mut saw_delta = false;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline && !(saw_snapshot && saw_delta) {
            let chunk = tokio::time::timeout(Duration::from_secs(2), sse_resp.chunk())
                .await
                .unwrap()
                .unwrap();
            let Some(bytes) = chunk else { break };
            buf.push_str(&String::from_utf8_lossy(&bytes));
            if !saw_snapshot && buf.contains("event: session_snapshot") {
                saw_snapshot = true;
                use std::io::Write;
                let mut f = std::fs::OpenOptions::new()
                    .append(true)
                    .open(&transcript)
                    .unwrap();
                writeln!(
                    f,
                    r#"{{"type":"user","uuid":"u4","timestamp":"2026-01-01T00:00:06Z","message":{{"role":"user","content":[{{"type":"tool_result","tool_use_id":"tool-delta-1","content":"hi\n"}}]}}}}"#
                )
                .unwrap();
                f.flush().unwrap();
            }
            if saw_snapshot && buf.contains("event: session_delta") && buf.contains("tool-delta-1") {
                saw_delta = true;
            }
        }
        assert!(saw_snapshot, "expected initial session_snapshot SSE frame");
        assert!(saw_delta, "expected live session_delta SSE frame after disk append");

        // 9. Unified Agent Session Store endpoints (Antigravity preview fallback + title + steps).
        let agy_db = dir.join("conversation_summaries.db");
        {
            let conn = rusqlite::Connection::open(&agy_db).unwrap();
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
                );
                INSERT INTO conversation_summaries VALUES
                    ('agy-1', '', 'hi', '2026-12-25 11:45:16+00:00', '[\"file:///tmp/demo\"]', 'CASCADE_RUN_STATUS_RUNNING', 'antigravity', '', 0, 1, 0),
                    ('agy-2', 'Final Title', 'hi', '2026-12-25 11:46:00+00:00', '[\"file:///tmp/demo\"]', 'CASCADE_RUN_STATUS_IDLE', 'antigravity', '', 0, 0, 0);",
            )
            .unwrap();
        }
        let store_title_res: Value = client
            .post(format!("{base_url}/v1/agent-core/store/title"))
            .bearer_auth(&token)
            .json(&json!({
                "provider": "google-antigravity",
                "session_id": "agy-1",
                "database_path": agy_db.to_string_lossy(),
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(store_title_res["resolved"]["title"], "hi");
        assert_eq!(store_title_res["resolved"]["source"], "antigravityPreview");
        assert_eq!(store_title_res["resolved"]["is_summary"], false);

        let store_summaries_res: Value = client
            .post(format!("{base_url}/v1/agent-core/store/antigravity/summaries"))
            .bearer_auth(&token)
            .json(&json!({
                "database_path": agy_db.to_string_lossy(),
                "include_all": true,
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(store_summaries_res["loaded"], true);
        assert_eq!(store_summaries_res["rows"].as_array().unwrap().len(), 2);

        // Deleting `agy-1` via `/v1/agent-core/sessions/delete` must tombstone it
        // in AdeckDaemon so subsequent summary queries exclude it immediately.
        let delete_res: Value = client
            .post(format!("{base_url}/v1/agent-core/sessions/delete"))
            .bearer_auth(&token)
            .json(&json!({
                "items": [{
                    "agent": "agy",
                    "session_id": "agy-1",
                    "transcript_path": "",
                }]
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(delete_res["ok"], true);

        let after_delete_res: Value = client
            .post(format!("{base_url}/v1/agent-core/store/antigravity/summaries"))
            .bearer_auth(&token)
            .json(&json!({
                "database_path": agy_db.to_string_lossy(),
                "include_all": true,
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let remaining = after_delete_res["rows"].as_array().unwrap();
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0]["conversation_id"], "agy-2");

        // Turn completion & live SSE tail-stream for Antigravity CANCELED interrupt.
        let agy_transcript = dir.join("agy-live.jsonl");
        std::fs::write(
            &agy_transcript,
            concat!(
                r#"{"step_index":1,"type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T09:00:00Z","content":"plan"}"#,
                "\n"
            ),
        )
        .unwrap();

        let completion_mid: Value = client
            .post(format!("{base_url}/v1/agent-core/turn/completion"))
            .bearer_auth(&token)
            .json(&json!({
                "source": "google-antigravity",
                "transcript_path": agy_transcript.to_string_lossy(),
                "include_activity": true,
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert!(completion_mid["completion"].is_null());
        assert!(completion_mid["activity_secs"].as_f64().is_some());

        // Start SSE tail-stream, wait for tail_ready, append PLANNER_RESPONSE CANCELED.
        let mut sse_resp = client
            .get(format!("{base_url}/v1/agent-core/transcript/tail-stream"))
            .bearer_auth(&token)
            .query(&[
                ("session_id", "agy-sse-1"),
                ("path", agy_transcript.to_string_lossy().as_ref()),
                ("source", "google-antigravity"),
            ])
            .send()
            .await
            .unwrap();
        assert_eq!(sse_resp.status(), reqwest::StatusCode::OK);

        let first_chunk = tokio::time::timeout(Duration::from_secs(3), sse_resp.chunk())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        let first_text = String::from_utf8_lossy(&first_chunk);
        assert!(first_text.contains("event: tail_ready"), "got: {first_text}");

        // Append a mid-thinking CANCELED step live and verify SSE delivers interrupted delta.
        {
            use std::io::Write as _;
            let mut f = std::fs::OpenOptions::new()
                .append(true)
                .open(&agy_transcript)
                .unwrap();
            writeln!(
                f,
                r#"{{"step_index":2,"type":"PLANNER_RESPONSE","status":"CANCELED","created_at":"2026-12-26T09:00:05Z","thinking":"interrupted"}}"#
            )
            .unwrap();
        }
        let mut collected = String::new();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline {
            if let Ok(Ok(Some(chunk))) =
                tokio::time::timeout(Duration::from_millis(500), sse_resp.chunk()).await
            {
                collected.push_str(&String::from_utf8_lossy(&chunk));
                if collected.contains("event: tail_delta") {
                    break;
                }
            }
        }
        assert!(
            collected.contains("event: tail_delta") && collected.contains("\"interrupted\":true"),
            "expected interrupted tail_delta, got: {collected}"
        );

        let completion_after: Value = client
            .post(format!("{base_url}/v1/agent-core/turn/completion"))
            .bearer_auth(&token)
            .json(&json!({
                "source": "google-antigravity",
                "transcript_path": agy_transcript.to_string_lossy(),
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(completion_after["completion"]["kind"], "completed");
        assert_eq!(completion_after["completion"]["interrupted"], true);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn session_query_and_reduce_endpoints_return_canonical_checklist_and_tool_meta() {
        let dir = std::env::temp_dir().join(format!(
            "adeck-checklist-api-test-{}",
            Uuid::new_v4()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let agy_path = dir.join("transcript.jsonl");
        std::fs::write(
            &agy_path,
            concat!(
                r#"{"step_index":1,"type":"USER_INPUT","content":"Build checklist"}"#,
                "\n",
                r#"{"step_index":2,"type":"PLANNER_RESPONSE","created_at":"2026-12-26T10:00:00Z","tool_calls":[{"name":"default_api:update_steps","args":{"steps":[{"title":"Core reducer","status":"done"},{"title":"UI dock","status":"in_progress"},{"title":"Push","status":"pending"}]}}]}"#,
                "\n"
            ),
        )
        .unwrap();

        let svc = AgentCoreService::new().unwrap();
        let resp = execute_session_query(
            &svc,
            SessionQueryRequest {
                agent_id: "agy".to_string(),
                path: agy_path.to_string_lossy().into_owned(),
                fields: vec!["tools".to_string(), "checklist".to_string()],
                if_none_match: None,
                after_revision: None,
                fallback_epoch_secs: None,
                limit: None,
                offset: None,
                tail: None,
                since_secs: None,
                include_tool_output: Some(false),
                max_patch_bytes: None,
            },
        )
        .await
        .expect("session query should succeed");

        let checklist = resp
            .checklist
            .flatten()
            .expect("checklist should be populated");
        assert_eq!(checklist.steps.len(), 3);
        assert_eq!(checklist.steps[0].title, "Core reducer");
        assert_eq!(checklist.steps[1].title, "UI dock");
        assert_eq!(checklist.source_tool.as_deref(), Some("default_api:update_steps"));

        let tools = resp.tools.expect("tools should be populated");
        assert_eq!(tools.len(), 1);
        let meta = tools[0]
            .checklist_meta
            .as_ref()
            .expect("checklist_meta should be populated on update_steps tool");
        assert_eq!(meta.kind, "replace");
        assert_eq!(meta.completed, 1);
        assert_eq!(meta.total, 3);
        assert_eq!(meta.active_title.as_deref(), Some("UI dock"));

        let reduced = reduce_checklist(Json(ReduceChecklistRequest {
            tools: vec![ToolUseRecord {
                id: "t1".into(),
                name: "TodoWrite".into(),
                input: r#"{"todos":[{"content":"Audit","status":"completed"},{"content":"Ship","status":"in_progress","activeForm":"Shipping"}]}"#.into(),
                output: None,
                status: "completed".into(),
                turn_id: Some("turn-1".into()),
                timestamp_secs: Some(1700000000.0),
            }],
        }))
        .await
        .expect("reduce_checklist should succeed");
        assert_eq!(reduced.0["ok"], true);
        assert_eq!(reduced.0["checklist"]["steps"].as_array().unwrap().len(), 2);
        assert_eq!(reduced.0["checklist"]["steps"][1]["active_form"], "Shipping");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn local_agent_detail_resolves_resumed_agy_via_pid_without_touching_app() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-local-agent-detail-test-{}-{}",
            std::process::id(),
            Uuid::new_v4()
        ));
        let agy_dir = tmp
            .join(".gemini/antigravity-cli/brain/8f805087-da4b-4e30-b4fc-8baceeb51e21/.system_generated/logs");
        std::fs::create_dir_all(&agy_dir).unwrap();
        let transcript = agy_dir.join("transcript.jsonl");
        std::fs::write(
            &transcript,
            concat!(
                r#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T10:00:00Z","content":"<USER_REQUEST>\n帮我生成一本绘本\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nlocal time\n</ADDITIONAL_METADATA>"}"#,
                "\n",
                r#"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T10:00:05Z","model":"gemini-4-neon","input_tokens":1200,"output_tokens":300,"content":"好的，我来帮你规划绘本故事和分镜。"}"#,
                "\n",
                r#"{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T10:01:00Z","content":"<USER_REQUEST>\n加上封面图\n</USER_REQUEST>"}"#,
                "\n",
                r#"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T10:01:10Z","model":"gemini-4-neon","input_tokens":1500,"output_tokens":400,"content":"封面图已生成完成。"}"#,
                "\n"
            ),
        )
        .unwrap();

        let svc = AgentCoreService::new().unwrap();
        let store = svc.session_store();

        // Simulate an auto-resumed osc7501 session (synthetic mobile binding UUID, no provider_session_id,
        // no transcript_path) whose live PID was launched with `agy --resume 8f805087-...`.
        let resolved = resolve_local_agent_transcript_path_with_pid_inspector(
            "2CD686CB-9886-4673-979D-17DE3E913E5C",
            Some("google-antigravity"),
            Some("/Users/dev/Projects/picture_books"),
            None,
            None,
            &[96386],
            &tmp.join("daemon"),
            &tmp,
            &store,
            |_pid| {
                Some(ExtractedAgentInvocation {
                    agent_id: "agy".to_string(),
                    executable_override: None,
                    session_id_from_argv: Some("8f805087-da4b-4e30-b4fc-8baceeb51e21".to_string()),
                    resumes_latest_session: false,
                    safe_arguments: vec![],
                    permission_mode: None,
                })
            },
        );
        assert_eq!(
            resolved,
            Some((
                "agy".to_string(),
                transcript.to_string_lossy().into_owned()
            ))
        );

        // Fresh session with NO --resume and NO --continue must NOT heuristically bind another session!
        let fresh = resolve_local_agent_transcript_path_with_pid_inspector(
            "99999999-AAAA-BBBB-CCCC-DDDDDDDDDDDD",
            Some("google-antigravity"),
            Some("/Users/dev/Projects/picture_books"),
            None,
            None,
            &[99999],
            &tmp.join("daemon"),
            &tmp,
            &store,
            |_pid| {
                Some(ExtractedAgentInvocation {
                    agent_id: "agy".to_string(),
                    executable_override: None,
                    session_id_from_argv: None,
                    resumes_latest_session: false,
                    safe_arguments: vec![],
                    permission_mode: None,
                })
            },
        );
        assert!(fresh.is_none(), "fresh session must never guess a sibling transcript");

        // Full daemon detail build via direct provider_session_id parses clean prompts & pagination.
        let detail = svc
            .load_local_agent_detail(
                LocalAgentDetailRequest {
                    session_id: "2CD686CB-9886-4673-979D-17DE3E913E5C".to_string(),
                    source: Some("google-antigravity".to_string()),
                    cwd: Some("/Users/dev/Projects/picture_books".to_string()),
                    transcript_path: None,
                    max_turns: Some(1),
                    before_turn_index: None,
                    is_encrypted_device_rpc: true,
                },
                Some(json!({
                    "session_id": "2CD686CB-9886-4673-979D-17DE3E913E5C",
                    "provider_session_id": "8f805087-da4b-4e30-b4fc-8baceeb51e21",
                    "source": "google-antigravity",
                    "cwd": "/Users/dev/Projects/picture_books",
                    "status": "idle",
                    "messages": [],
                })),
                12,
                tmp.join("daemon"),
                tmp.clone(),
            )
            .await
            .unwrap();

        assert_eq!(detail["total_turns"], 2);
        assert_eq!(detail["start_turn_index"], 1);
        assert_eq!(detail["has_more"], true);
        let turns = detail["turns"].as_array().unwrap();
        assert_eq!(turns.len(), 1);
        assert_eq!(turns[0]["prompt"], "加上封面图");
        assert_eq!(turns[0]["responses"][0], "封面图已生成完成。");

        // Paginate backward to turn 0 and confirm <USER_REQUEST>/<ADDITIONAL_METADATA> wrappers were stripped.
        let older = svc
            .load_local_agent_detail(
                LocalAgentDetailRequest {
                    session_id: "2CD686CB-9886-4673-979D-17DE3E913E5C".to_string(),
                    source: Some("google-antigravity".to_string()),
                    cwd: Some("/Users/dev/Projects/picture_books".to_string()),
                    transcript_path: None,
                    max_turns: Some(10),
                    before_turn_index: Some(1),
                    is_encrypted_device_rpc: true,
                },
                Some(json!({
                    "session_id": "2CD686CB-9886-4673-979D-17DE3E913E5C",
                    "provider_session_id": "8f805087-da4b-4e30-b4fc-8baceeb51e21",
                    "source": "google-antigravity",
                    "cwd": "/Users/dev/Projects/picture_books",
                    "status": "idle",
                    "messages": [],
                })),
                12,
                tmp.join("daemon"),
                tmp.clone(),
            )
            .await
            .unwrap();

        assert_eq!(older["total_turns"], 2);
        assert_eq!(older["start_turn_index"], 0);
        assert_eq!(older["has_more"], false);

        // Switching to a brand-new provider session ID (e.g. via `/clear` on a resumed CLI)
        // must NEVER fall back to the process's stale `--resume <old-id>` argv.
        let after_switch = resolve_local_agent_transcript_path_with_pid_inspector(
            "2CD686CB-9886-4673-979D-17DE3E913E5C",
            Some("google-antigravity"),
            Some("/Users/dev/Projects/picture_books"),
            None,
            Some("00000000-0000-0000-0000-00000000new1"),
            &[96386],
            &tmp.join("daemon"),
            &tmp,
            &store,
            |_pid| {
                Some(ExtractedAgentInvocation {
                    agent_id: "agy".to_string(),
                    executable_override: None,
                    session_id_from_argv: Some("8f805087-da4b-4e30-b4fc-8baceeb51e21".to_string()),
                    resumes_latest_session: false,
                    safe_arguments: vec![],
                    permission_mode: None,
                })
            },
        );
        assert!(
            after_switch.is_none(),
            "new provider_session_id with unflushed transcript must not fall back to stale --resume argv"
        );

        // Cleared live mounted agent must return empty turns even if the client still sent
        // the pre-clear `transcript_path` in the request during the snapshot race window.
        let cleared_detail = svc
            .load_local_agent_detail(
                LocalAgentDetailRequest {
                    session_id: "2CD686CB-9886-4673-979D-17DE3E913E5C".to_string(),
                    source: Some("google-antigravity".to_string()),
                    cwd: Some("/Users/dev/Projects/picture_books".to_string()),
                    transcript_path: Some(transcript.to_string_lossy().into_owned()),
                    max_turns: Some(10),
                    before_turn_index: None,
                    is_encrypted_device_rpc: true,
                },
                Some(json!({
                    "session_id": "2CD686CB-9886-4673-979D-17DE3E913E5C",
                    "source": "google-antigravity",
                    "cwd": "/Users/dev/Projects/picture_books",
                    "status": "idle",
                    "conversation_cleared": true,
                    "conversation_generation": 1,
                    "messages": [],
                })),
                13,
                tmp.join("daemon"),
                tmp.clone(),
            )
            .await
            .unwrap();
        assert_eq!(cleared_detail["total_turns"], 0);
        assert_eq!(cleared_detail["turns"].as_array().unwrap().len(), 0);
        let older_turns = older["turns"].as_array().unwrap();
        assert_eq!(older_turns.len(), 1);
        assert_eq!(older_turns[0]["prompt"], "帮我生成一本绘本");
        assert_eq!(older_turns[0]["responses"][0], "好的，我来帮你规划绘本故事和分镜。");

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn migrated_bypass_endpoints_work_end_to_end_via_http() {
        let (base_url, token, dir) = spawn_authenticated_test_server().await;
        let client = reqwest::Client::new();

        // 1. Contribution diffs endpoint
        let contrib_root = dir.join("contrib");
        let states = contrib_root.join("turn-snapshots");
        let blobs = contrib_root.join("snapshot-blobs");
        std::fs::create_dir_all(&states).unwrap();
        std::fs::create_dir_all(&blobs).unwrap();
        std::fs::write(blobs.join("b1"), "let x = 1\n").unwrap();
        std::fs::write(blobs.join("b2"), "let x = 2\n").unwrap();
        std::fs::write(
            states.join("sess-c-t1.json"),
            serde_json::to_vec(&json!({
                "turnId": "t1",
                "toolSpans": {
                    "s1": {
                        "toolName": "Edit",
                        "startedAt": "2026-12-26T10:00:00Z",
                        "roots": {
                            "r1": {
                                "before": { "files": { "a.swift": { "exists": true, "blobId": "b1" } } },
                                "after": { "files": { "a.swift": { "exists": true, "blobId": "b2" } } }
                            }
                        }
                    }
                }
            }))
            .unwrap(),
        )
        .unwrap();

        let contrib_res: Value = client
            .post(format!("{base_url}/v1/agent-core/diff/contribution"))
            .bearer_auth(&token)
            .json(&json!({
                "session_id": "sess-c",
                "log_directory": contrib_root.to_string_lossy(),
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(contrib_res["ok"], true);
        assert_eq!(contrib_res["diffs"].as_array().unwrap().len(), 1);
        assert_eq!(contrib_res["diffs"][0]["additions"], 1);
        assert_eq!(contrib_res["diffs"][0]["deletions"], 1);

        // 2. Codex rollout rate-limits endpoint
        let rate_res: Value = client
            .post(format!("{base_url}/v1/agent-core/signals/codex-rate-limits"))
            .bearer_auth(&token)
            .json(&json!({
                "jsonl": "{\"timestamp\":\"2026-12-10T02:00:00Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"rate_limits\":{\"plan_type\":\"plus\",\"primary\":{\"used_percent\":33,\"window_minutes\":300}}}}\n",
                "fallback_secs": 1000.0
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(rate_res["ok"], true);
        assert_eq!(rate_res["snapshot"]["plan_type"], "plus");
        assert_eq!(rate_res["snapshot"]["primary"]["used_percent"], 33.0);

        // 3. Cursor auth_token endpoint
        let vscdb = dir.join("state.vscdb");
        {
            let conn = rusqlite::Connection::open(&vscdb).unwrap();
            conn.execute_batch(
                "CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value TEXT);
                 INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', 'jwt.payload.sig');",
            )
            .unwrap();
        }
        let cursor_auth: Value = client
            .post(format!("{base_url}/v1/agent-core/cursor-store/query"))
            .bearer_auth(&token)
            .json(&json!({
                "fields": ["auth_token"],
                "vscdb_path": vscdb.to_string_lossy(),
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(cursor_auth["auth_token"], "jwt.payload.sig");

        // 4. Tail-scan by file path (including Codex response_item)
        let rollout_dir = dir.join("rollouts");
        std::fs::create_dir_all(&rollout_dir).unwrap();
        let rollout_path = rollout_dir.join("rollout-2026-12-26T10-00-00-11111111-2222-3333-4444-555555555555.jsonl");
        std::fs::write(
            &rollout_path,
            concat!(
                r#"{"type":"session_meta","payload":{"id":"11111111-2222-3333-4444-555555555555","cwd":"/tmp/demo-ws"}}"#,
                "\n",
                r#"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Hello Codex"}]}}"#,
                "\n",
                r#"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Hi from Codex"}]}}"#,
                "\n"
            ),
        )
        .unwrap();

        let tail_res: Value = client
            .post(format!("{base_url}/v1/agent-core/transcript/tail-scan"))
            .bearer_auth(&token)
            .json(&json!({
                "path": rollout_path.to_string_lossy(),
                "tail_bytes": 4096,
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(tail_res["delta"]["last_user_prompt"], "Hello Codex");
        assert_eq!(tail_res["delta"]["last_assistant_message"], "Hi from Codex");

        // 5. Scan-rollouts endpoint
        let scan_res: Value = client
            .post(format!("{base_url}/v1/agent-core/sessions/scan-rollouts"))
            .bearer_auth(&token)
            .json(&json!({
                "provider": "codex",
                "bases": [rollout_dir.to_string_lossy()],
                "cwd": "/tmp/demo-ws",
                "limit": 10,
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(scan_res["ok"], true);
        assert_eq!(scan_res["sessions"].as_array().unwrap().len(), 1);
        assert_eq!(
            scan_res["sessions"][0]["session_id"],
            "11111111-2222-3333-4444-555555555555"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn local_history_index_discovers_all_directories_and_revalidates() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-history-index-test-{}",
            Uuid::new_v4()
        ));
        let ws_a = tmp.join("workspace-alpha");
        let ws_b = tmp.join("workspace-beta");
        let claude_proj = tmp.join(".claude/projects/-tmp-alpha");
        std::fs::create_dir_all(&ws_a).unwrap();
        std::fs::create_dir_all(&ws_b).unwrap();
        std::fs::create_dir_all(&claude_proj).unwrap();

        let sess_a = claude_proj.join("sess-alpha-1.jsonl");
        std::fs::write(
            &sess_a,
            format!(
                "{{\"type\":\"user\",\"uuid\":\"u1\",\"cwd\":{},\"timestamp\":\"2026-12-26T10:00:00Z\",\"message\":{{\"role\":\"user\",\"content\":\"Fix alpha layout\"}}}}\n{{\"type\":\"assistant\",\"timestamp\":\"2026-12-26T10:00:05Z\",\"message\":{{\"id\":\"m1\",\"content\":[{{\"type\":\"text\",\"text\":\"Alpha layout fixed.\"}}]}}}}\n",
                serde_json::to_string(&ws_a.to_string_lossy()).unwrap()
            ),
        )
        .unwrap();

        let sess_b = claude_proj.join("sess-beta-1.jsonl");
        std::fs::write(
            &sess_b,
            format!(
                "{{\"type\":\"user\",\"uuid\":\"u2\",\"cwd\":{},\"timestamp\":\"2026-12-26T11:00:00Z\",\"message\":{{\"role\":\"user\",\"content\":\"Refactor beta parser\"}}}}\n",
                serde_json::to_string(&ws_b.to_string_lossy()).unwrap()
            ),
        )
        .unwrap();

        let svc = AgentCoreService::new().unwrap();
        let no_exclusion = BotExecutionExclusionFilter::default();
        let first = svc
            .load_local_history_index(LocalHistoryIndexRequest::default(), tmp.clone(), &no_exclusion)
            .await
            .unwrap();
        assert_eq!(first["unchanged"], false);
        assert_eq!(first["total"], 2);
        let items = first["items"].as_array().unwrap();
        assert_eq!(items.len(), 2);
        assert!(items.iter().all(|item| item.get("turns").is_none()));
        let sig = first["signature"].as_i64().unwrap();

        // Conditional revalidation returns compact unchanged response.
        let second = svc
            .load_local_history_index(
                LocalHistoryIndexRequest {
                    known_signature: Some(sig),
                    ..Default::default()
                },
                tmp.clone(),
                &no_exclusion,
            )
            .await
            .unwrap();
        assert_eq!(second["unchanged"], true);
        assert!(second.get("items").is_none());

        // Bot execution records (daemon/bot workspace, Coordinator prompt title, or
        // state.db coordinator_cli_session_id inside a normal repo) are excluded.
        let bot_ws = tmp.join(".adeck/daemon/bot/Assistant/Session1-270101-18_00_00");
        std::fs::create_dir_all(&bot_ws).unwrap();
        std::fs::write(
            claude_proj.join("sess-bot-ws.jsonl"),
            format!(
                "{{\"type\":\"user\",\"uuid\":\"u3\",\"cwd\":{},\"timestamp\":\"2026-12-26T12:00:00Z\",\"message\":{{\"role\":\"user\",\"content\":\"Summarize today\"}}}}\n",
                serde_json::to_string(&bot_ws.to_string_lossy()).unwrap()
            ),
        )
        .unwrap();
        std::fs::write(
            claude_proj.join("sess-bot-prompt.jsonl"),
            format!(
                "{{\"type\":\"user\",\"uuid\":\"u4\",\"cwd\":{},\"timestamp\":\"2026-12-26T13:00:00Z\",\"message\":{{\"role\":\"user\",\"content\":\"You are AdeckDaemon Coordinator for isolated session s1\"}}}}\n",
                serde_json::to_string(&ws_a.to_string_lossy()).unwrap()
            ),
        )
        .unwrap();
        // Normal user session discussing broker.rs must NOT be falsely filtered even if
        // assistant text quotes the Coordinator preamble string.
        std::fs::write(
            claude_proj.join("sess-normal-adeck-dev.jsonl"),
            format!(
                "{{\"type\":\"user\",\"uuid\":\"u5\",\"cwd\":{},\"timestamp\":\"2026-12-26T14:00:00Z\",\"message\":{{\"role\":\"user\",\"content\":\"Review broker prompt logic\"}}}}\n{{\"type\":\"assistant\",\"timestamp\":\"2026-12-26T14:00:05Z\",\"message\":{{\"id\":\"m5\",\"content\":[{{\"type\":\"text\",\"text\":\"Line 2867 writes You are AdeckDaemon Coordinator.\"}}]}}}}\n",
                serde_json::to_string(&ws_a.to_string_lossy()).unwrap()
            ),
        )
        .unwrap();
        let store = adeck_daemon_core::StateStore::open_in_memory().unwrap();
        let (bot_sess, _) = store
            .resolve_or_create_session(
                "mac:bot-filter-test",
                &[],
                None,
                adeck_daemon_core::ChannelKind::MacClient,
                &json!({}),
                Some("Bot Session"),
                Some("local"),
                Some(&ws_b.to_string_lossy()),
                None,
            )
            .unwrap();
        store
            .update_session_coordinator_cli_session_id(&bot_sess.id, Some("sess-beta-1"))
            .unwrap();

        let svc_filtered = AgentCoreService::new().unwrap();
        let exclusion = BotExecutionExclusionFilter::from_store(
            &store,
            &tmp.join(".adeck/daemon"),
            &tmp,
        );
        let filtered = svc_filtered
            .load_local_history_index(LocalHistoryIndexRequest::default(), tmp.clone(), &exclusion)
            .await
            .unwrap();
        let mut filtered_ids: Vec<&str> = filtered["items"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|i| i["session_id"].as_str())
            .collect();
        filtered_ids.sort_unstable();
        assert_eq!(filtered_ids, vec!["sess-alpha-1", "sess-normal-adeck-dev"]);

        // Lazy detail lookup for a non-running historical session using transcript_path succeeds.
        let alpha_item = items
            .iter()
            .find(|i| i["session_id"] == "sess-alpha-1")
            .unwrap();
        let detail = svc
            .load_local_agent_detail(
                LocalAgentDetailRequest {
                    session_id: "sess-alpha-1".to_string(),
                    source: Some("claude".to_string()),
                    cwd: alpha_item["cwd"].as_str().map(ToString::to_string),
                    transcript_path: alpha_item["transcript_path"].as_str().map(ToString::to_string),
                    max_turns: Some(10),
                    before_turn_index: None,
                    is_encrypted_device_rpc: true,
                },
                None,
                0,
                tmp.join("daemon"),
                tmp.clone(),
            )
            .await
            .unwrap();
        assert_eq!(detail["total_turns"], 1);
        assert_eq!(detail["turns"][0]["prompt"], "Fix alpha layout");
        assert_eq!(detail["turns"][0]["responses"][0], "Alpha layout fixed.");

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn parse_and_session_caches_enforce_lru_byte_budget_and_idle_ttl() {
        // 1. BoundedParseCache enforces byte budget and refreshes LRU order on get().
        let mut parse_cache = BoundedParseCache::with_limits(8, 2_000, Duration::from_secs(60));
        let payload_a = Arc::new(json!({ "text": "a".repeat(700) }));
        let payload_b = Arc::new(json!({ "text": "b".repeat(700) }));
        let payload_c = Arc::new(json!({ "text": "c".repeat(700) }));
        parse_cache.insert("k-a".into(), payload_a);
        parse_cache.insert("k-b".into(), payload_b);
        // Touch k-a so k-b becomes the least-recently-used entry.
        assert!(parse_cache.get("k-a").is_some());
        parse_cache.insert("k-c".into(), payload_c);
        assert!(parse_cache.get("k-a").is_some(), "recently read entry must survive byte-budget eviction");
        assert!(parse_cache.get("k-b").is_none(), "oldest untouched entry must be evicted under byte budget");
        assert!(parse_cache.get("k-c").is_some());

        // Single oversized entry (> 50% budget) is skipped rather than thrashing the whole cache.
        let huge = Arc::new(json!({ "text": "x".repeat(1_500) }));
        parse_cache.insert("k-huge".into(), huge);
        assert!(parse_cache.get("k-huge").is_none());

        // Idle TTL eviction reclaims expired entries and zeros total_bytes.
        let evicted = parse_cache.evict_expired(Instant::now() + Duration::from_secs(120));
        assert_eq!(evicted, 2);
        assert_eq!(parse_cache.total_bytes, 0);

        // 2. BoundedSessionStateCache enforces LRU and protects actively watched sessions on TTL sweep.
        let mut state_cache = BoundedSessionStateCache::with_limits(2, Duration::from_secs(60));
        let _ = state_cache.get_or_create("claude", "/tmp/a.jsonl");
        let _ = state_cache.get_or_create("claude", "/tmp/b.jsonl");
        // Touch a so b is evicted when c arrives.
        let _ = state_cache.get_or_create("claude", "/tmp/a.jsonl");
        let _ = state_cache.get_or_create("claude", "/tmp/c.jsonl");
        assert!(state_cache.entries.contains_key(&("claude".into(), "/tmp/a.jsonl".into())));
        assert!(!state_cache.entries.contains_key(&("claude".into(), "/tmp/b.jsonl".into())));
        assert!(state_cache.entries.contains_key(&("claude".into(), "/tmp/c.jsonl".into())));

        let mut protected = HashSet::new();
        protected.insert(("claude".to_string(), "/tmp/a.jsonl".to_string()));
        let swept = state_cache.evict_expired(Instant::now() + Duration::from_secs(120), &protected);
        assert_eq!(swept, 1);
        assert!(state_cache.entries.contains_key(&("claude".into(), "/tmp/a.jsonl".into())));
        assert!(!state_cache.entries.contains_key(&("claude".into(), "/tmp/c.jsonl".into())));
    }

    #[tokio::test]
    async fn daemon_store_and_rollout_endpoints_exclude_bot_executions() {
        let dir = std::env::temp_dir().join(format!(
            "adeck-daemon-bot-endpoints-{}-{}",
            std::process::id(),
            Uuid::new_v4()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let cfg = EngineConfig::with_data_dir(dir.clone(), None, "claude".to_string());
        let ctx = AppContext::initialize(cfg).unwrap();

        // Register a Bot session in state.db whose coordinator_cli_session_id ran inside a user repo.
        let user_repo = dir.join("Projects/my-bot-app");
        let bot_ws = dir.join("bot/Assistant/Session1-270102-10_00_00");
        std::fs::create_dir_all(&user_repo).unwrap();
        std::fs::create_dir_all(&bot_ws).unwrap();
        let user_repo_str = user_repo.to_string_lossy().to_string();
        let bot_ws_str = bot_ws.to_string_lossy().to_string();

        let (bot_sess, _) = ctx
            .store
            .resolve_or_create_session(
                "mac:bot-endpoint-filter-test",
                &[],
                None,
                adeck_daemon_core::ChannelKind::MacClient,
                &json!({}),
                Some("Bot Session"),
                Some("local"),
                Some(&user_repo_str),
                None,
            )
            .unwrap();
        ctx.store
            .update_session_coordinator_cli_session_id(&bot_sess.id, Some("agy-bot-tracked"))
            .unwrap();

        let token = "test-bot-filter-token".to_string();
        let app = crate::api::build_authenticated_tcp_router(ctx, token.clone());
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });
        let base_url = format!("http://{addr}");
        let client = reqwest::Client::new();

        // 1. Antigravity summaries: include_all=true excludes Bot Coordinator preview,
        //    summarized Coordinator preview, tracked CLI session ID, Bot child subagents,
        //    and Bot-managed workspaces; explicit session_ids lookup remains unfiltered.
        let agy_db = dir.join("conversation_summaries.db");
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
            for (id, title, preview, uri, parent, depth) in [
                ("agy-user", "Fix tests", "Fix tests", user_uri.as_str(), "", 0),
                ("agy-user-sub", "Subagent", "Search", user_uri.as_str(), "agy-user", 1),
                (
                    "agy-bot-preview",
                    "",
                    "You are AdeckDaemon Coordinator for isolated session s1",
                    user_uri.as_str(),
                    "",
                    0,
                ),
                (
                    "agy-bot-summary",
                    "Daily summary",
                    "You are AdeckDaemon Coordinator for isolated session s2",
                    user_uri.as_str(),
                    "",
                    0,
                ),
                ("agy-bot-summary-sub", "Bot child", "Inspect", user_uri.as_str(), "agy-bot-summary", 1),
                ("agy-bot-tracked", "Check CI", "Check CI", user_uri.as_str(), "", 0),
                ("agy-bot-ws", "Normal title", "Hello", bot_uri.as_str(), "", 0),
            ] {
                conn.execute(
                    "INSERT INTO conversation_summaries VALUES (?1, ?2, ?3, '2027-01-02 10:00:00+00:00', ?4, 'CASCADE_RUN_STATUS_IDLE', 'antigravity', ?5, ?6, 0, 0)",
                    rusqlite::params![id, title, preview, uri, parent, depth],
                )
                .unwrap();
            }
        }

        let agy_all: Value = client
            .post(format!("{base_url}/v1/agent-core/store/antigravity/summaries"))
            .bearer_auth(&token)
            .json(&json!({
                "database_path": agy_db.to_string_lossy(),
                "include_all": true,
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let mut agy_ids: Vec<&str> = agy_all["rows"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|r| r["conversation_id"].as_str())
            .collect();
        agy_ids.sort_unstable();
        assert_eq!(agy_ids, vec!["agy-user", "agy-user-sub"]);

        // Explicit by-ID lookup still resolves tracked Bot conversation metadata.
        let agy_explicit: Value = client
            .post(format!("{base_url}/v1/agent-core/store/antigravity/summaries"))
            .bearer_auth(&token)
            .json(&json!({
                "database_path": agy_db.to_string_lossy(),
                "session_ids": ["agy-bot-tracked"],
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(agy_explicit["summaries"]["agy-bot-tracked"]["title"], "Check CI");

        // 2. OpenCode store listing excludes Bot executions before applying limit.
        let oc_db = dir.join("opencode.db");
        {
            let conn = rusqlite::Connection::open(&oc_db).unwrap();
            conn.execute_batch(
                "CREATE TABLE session (
                    id TEXT PRIMARY KEY,
                    title TEXT NOT NULL DEFAULT '',
                    directory TEXT NOT NULL DEFAULT '',
                    time_updated INTEGER NOT NULL DEFAULT 0,
                    time_archived INTEGER
                );",
            )
            .unwrap();
            conn.execute(
                "INSERT INTO session VALUES ('oc-bot-1', 'You are AdeckDaemon Coordinator for isolated session s1', ?1, 3000, NULL)",
                [&user_repo_str],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO session VALUES ('oc-bot-2', 'Workspace task', ?1, 2000, NULL)",
                [&bot_ws_str],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO session VALUES ('oc-user-1', 'Implement API', ?1, 1000, NULL)",
                [&user_repo_str],
            )
            .unwrap();
        }
        let oc_res: Value = client
            .post(format!("{base_url}/v1/agent-core/store/opencode/sessions"))
            .bearer_auth(&token)
            .json(&json!({
                "database_path": oc_db.to_string_lossy(),
                "cwd_normalized": user_repo_str.to_lowercase(),
                "limit": 1,
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let oc_ids: Vec<&str> = oc_res["rows"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|r| r["id"].as_str())
            .collect();
        assert_eq!(oc_ids, vec!["oc-user-1"]);

        // 3. Scan-rollouts excludes Bot Coordinator rollouts before applying limit.
        let rollouts = dir.join("rollouts");
        std::fs::create_dir_all(&rollouts).unwrap();
        std::fs::write(
            rollouts.join("rollout-2027-01-02T10-00-00-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.jsonl"),
            format!(
                "{{\"type\":\"session_meta\",\"payload\":{{\"cwd\":{}}}}}\n{{\"type\":\"response_item\",\"payload\":{{\"type\":\"message\",\"role\":\"user\",\"content\":[{{\"type\":\"input_text\",\"text\":\"Fix parser\"}}]}}}}\n",
                serde_json::to_string(&user_repo_str).unwrap()
            ),
        )
        .unwrap();
        std::fs::write(
            rollouts.join("rollout-2027-01-02T10-05-00-bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb.jsonl"),
            format!(
                "{{\"type\":\"session_meta\",\"payload\":{{\"cwd\":{}}}}}\n{{\"type\":\"response_item\",\"payload\":{{\"type\":\"message\",\"role\":\"user\",\"content\":[{{\"type\":\"input_text\",\"text\":\"You are AdeckDaemon Coordinator for isolated session s9\"}}]}}}}\n",
                serde_json::to_string(&user_repo_str).unwrap()
            ),
        )
        .unwrap();
        let rollout_res: Value = client
            .post(format!("{base_url}/v1/agent-core/sessions/scan-rollouts"))
            .bearer_auth(&token)
            .json(&json!({
                "provider": "codex",
                "bases": [rollouts.to_string_lossy()],
                "cwd": user_repo_str,
                "limit": 1,
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let rollout_ids: Vec<&str> = rollout_res["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|r| r["session_id"].as_str())
            .collect();
        assert_eq!(rollout_ids, vec!["aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"]);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
