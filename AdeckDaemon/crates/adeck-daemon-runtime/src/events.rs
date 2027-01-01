use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, Mutex};

use anyhow::Result;
use chrono::Utc;
use adeck_daemon_core::{EventRecord, StateStore};
use tokio::sync::broadcast;
use tracing::debug;

use crate::event_log::{
    DEFAULT_EVENT_LOG_MAX_FILE_BYTES, DEFAULT_EVENT_LOG_MAX_FILES, RotatingEventLog,
};

/// Number of most recent events retained in RAM for O(1) SSE backlog and
/// debug-snapshot queries without reading disk or locking SQLite.
const IN_MEMORY_EVENT_RING_CAP: usize = 512;

struct EventBusInner {
    tx: broadcast::Sender<EventRecord>,
    next_seq: AtomicI64,
    recent: Mutex<VecDeque<EventRecord>>,
    file_log: Option<RotatingEventLog>,
}

/// Event bus combining a bounded in-memory ring + broadcast channel for
/// low-latency SSE/channel fan-out with an optional bounded rotating NDJSON
/// debug event log in Cache (`15 MiB × 3` ring by default).
///
/// Events are never written to SQLite `state.db`, preventing unbounded database
/// growth while remaining inspectable and safely cleanable in Cache.
#[derive(Clone)]
pub struct EventBus {
    inner: Arc<EventBusInner>,
}

impl EventBus {
    /// Creates an in-memory-only event bus (used by unit tests and lightweight
    /// harnesses without a Cache directory).
    pub fn new(_store: Arc<StateStore>) -> Self {
        let (tx, _) = broadcast::channel(2048);
        Self {
            inner: Arc::new(EventBusInner {
                tx,
                next_seq: AtomicI64::new(0),
                recent: Mutex::new(VecDeque::with_capacity(IN_MEMORY_EVENT_RING_CAP)),
                file_log: None,
            }),
        }
    }

    /// Creates an event bus backed by a bounded rotating NDJSON debug log in
    /// `events_cache_dir` (default: 15 MiB per file, 3-file ring).
    pub fn with_cache_dir(events_cache_dir: PathBuf) -> Self {
        Self::with_rotating_log(
            events_cache_dir,
            DEFAULT_EVENT_LOG_MAX_FILE_BYTES,
            DEFAULT_EVENT_LOG_MAX_FILES,
        )
    }

    /// Creates an event bus with custom rotating log dimensions.
    pub fn with_rotating_log(
        events_cache_dir: PathBuf,
        max_file_bytes: u64,
        max_files: usize,
    ) -> Self {
        let (tx, _) = broadcast::channel(2048);
        let file_log = RotatingEventLog::new(events_cache_dir, max_file_bytes, max_files);
        let seeded = file_log.read_tail(IN_MEMORY_EVENT_RING_CAP);
        let initial_seq = seeded.last().map(|r| r.seq).unwrap_or(0);
        let mut recent = VecDeque::with_capacity(IN_MEMORY_EVENT_RING_CAP);
        for rec in seeded {
            recent.push_back(rec);
        }
        Self {
            inner: Arc::new(EventBusInner {
                tx,
                next_seq: AtomicI64::new(initial_seq),
                recent: Mutex::new(recent),
                file_log: Some(file_log),
            }),
        }
    }

    pub fn emit(
        &self,
        event_type: &str,
        session_id: Option<&str>,
        dispatch_id: Option<&str>,
        target_id: Option<&str>,
        payload: serde_json::Value,
    ) -> Result<EventRecord> {
        let seq = self.inner.next_seq.fetch_add(1, Ordering::Relaxed) + 1;
        let record = EventRecord {
            seq,
            event_type: event_type.to_string(),
            session_id: session_id.map(ToString::to_string),
            dispatch_id: dispatch_id.map(ToString::to_string),
            target_id: target_id.map(ToString::to_string),
            payload,
            created_at: Utc::now(),
        };

        {
            let mut ring = self.inner.recent.lock().unwrap();
            if ring.len() >= IN_MEMORY_EVENT_RING_CAP {
                ring.pop_front();
            }
            ring.push_back(record.clone());
        }

        if let Some(ref log) = self.inner.file_log
            && let Err(err) = log.append(&record)
        {
            debug!(
                error = %err,
                event_type = %record.event_type,
                "failed to append debug event to rotating cache log"
            );
        }

        let _ = self.inner.tx.send(record.clone());
        Ok(record)
    }

    /// Broadcast a high-frequency live-only event (such as token streaming deltas)
    /// without persisting it to the rotating debug log. Uses `seq == 0` so SSE
    /// clients do not advance their replay cursor.
    pub fn emit_ephemeral(
        &self,
        event_type: &str,
        session_id: Option<&str>,
        dispatch_id: Option<&str>,
        target_id: Option<&str>,
        payload: serde_json::Value,
    ) {
        let record = EventRecord {
            seq: 0,
            event_type: event_type.to_string(),
            session_id: session_id.map(ToString::to_string),
            dispatch_id: dispatch_id.map(ToString::to_string),
            target_id: target_id.map(ToString::to_string),
            payload,
            created_at: Utc::now(),
        };
        let _ = self.inner.tx.send(record);
    }

    pub fn subscribe(&self) -> broadcast::Receiver<EventRecord> {
        self.inner.tx.subscribe()
    }

    /// Returns the most recent `limit` events ordered chronologically (oldest to newest),
    /// used to seed a fresh SSE client without replaying ancient history.
    pub fn list_latest_events(&self, limit: usize) -> Vec<EventRecord> {
        let limit = limit.clamp(1, 500);
        let ring = self.inner.recent.lock().unwrap();
        let skip = ring.len().saturating_sub(limit);
        ring.iter().skip(skip).cloned().collect()
    }

    /// Returns up to `limit` events with `seq > since_seq` ordered chronologically.
    pub fn list_events_since(&self, since_seq: i64, limit: usize) -> Vec<EventRecord> {
        let limit = limit.clamp(1, 500);
        let need_disk_scan = {
            let ring = self.inner.recent.lock().unwrap();
            match ring.front() {
                Some(oldest) if oldest.seq <= since_seq + 1 => {
                    return ring
                        .iter()
                        .filter(|ev| ev.seq > since_seq)
                        .take(limit)
                        .cloned()
                        .collect();
                }
                None => self.inner.file_log.is_some(),
                Some(_) => self.inner.file_log.is_some(),
            }
        };

        if need_disk_scan
            && let Some(ref log) = self.inner.file_log
        {
            return log.read_since_seq(since_seq, limit);
        }

        let ring = self.inner.recent.lock().unwrap();
        ring.iter()
            .filter(|ev| ev.seq > since_seq)
            .take(limit)
            .cloned()
            .collect()
    }

    /// Returns the newest AdeckDaemon lifecycle events (newest first), excluding
    /// noisy passive host CLI observations and unattributed passive hooks.
    pub fn list_recent_debug_events(&self, limit: usize) -> Vec<EventRecord> {
        let limit = limit.clamp(1, 500);
        let (mut matched, ring_was_full) = {
            let ring = self.inner.recent.lock().unwrap();
            let items: Vec<EventRecord> = ring
                .iter()
                .rev()
                .filter(|ev| is_debug_snapshot_event(ev))
                .take(limit)
                .cloned()
                .collect();
            (items, ring.len() >= IN_MEMORY_EVENT_RING_CAP)
        };

        if matched.len() < limit
            && ring_was_full
            && let Some(ref log) = self.inner.file_log
        {
            matched = log.read_recent_matching(
                limit,
                |raw| {
                    !raw.contains("\"event_type\":\"passive_session.updated\"")
                        && !raw.contains("\"event_type\":\"turn.delta\"")
                },
                is_debug_snapshot_event,
            );
        }
        matched
    }

    /// Returns recent coordinator turn lifecycle events (newest first) from the
    /// in-memory ring and Cache rotating log so `ExecutionBroker` can rehydrate
    /// recent turns across daemon restarts without touching SQLite `events`.
    pub fn list_recent_coordinator_turn_events(&self, limit: usize) -> Vec<EventRecord> {
        let limit = limit.clamp(1, 200);
        if let Some(ref log) = self.inner.file_log {
            let from_log = log.read_recent_matching(
                limit,
                |raw| {
                    raw.contains("\"turn.started\"")
                        || raw.contains("\"turn.completed\"")
                        || raw.contains("\"turn.error\"")
                        || raw.contains("\"turn.stopped\"")
                },
                is_coordinator_turn_event,
            );
            if !from_log.is_empty() {
                return from_log;
            }
        }
        let ring = self.inner.recent.lock().unwrap();
        ring.iter()
            .rev()
            .filter(|ev| is_coordinator_turn_event(ev))
            .take(limit)
            .cloned()
            .collect()
    }

    pub fn event_log_dir(&self) -> Option<&Path> {
        self.inner.file_log.as_ref().map(|l| l.dir())
    }

    /// Safely remove a single managed rotating event log file from Cache
    /// (`events.log`, `events.log.1`, `events.log.2`) without racing writers.
    pub fn remove_cache_log_file(&self, filename: &str) -> std::io::Result<u64> {
        let Some(ref log) = self.inner.file_log else {
            return Err(std::io::Error::new(
                std::io::ErrorKind::NotFound,
                "rotating event cache log is not enabled",
            ));
        };
        log.remove_file(filename)
    }
}

fn is_debug_snapshot_event(ev: &EventRecord) -> bool {
    if ev.event_type == "passive_session.updated" || ev.event_type == "turn.delta" {
        return false;
    }
    if ev.event_type.starts_with("hook.")
        && ev.session_id.as_deref().unwrap_or("").is_empty()
        && ev.dispatch_id.as_deref().unwrap_or("").is_empty()
    {
        return false;
    }
    true
}

fn is_coordinator_turn_event(ev: &EventRecord) -> bool {
    matches!(
        ev.event_type.as_str(),
        "turn.started" | "turn.completed" | "turn.error" | "turn.stopped"
    )
}
