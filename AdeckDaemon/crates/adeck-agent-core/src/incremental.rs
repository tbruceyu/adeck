//! Incremental byte-offset transcript tailing and typed session bundle caching.
//!
//! For append-only JSONL engines (`claude`, `codex`, `traecli`, `agy`, and JSONL
//! `cursor` transcripts), `IncrementalSessionState` tracks the inode, file size,
//! and parsed byte offset so subsequent refreshes seek directly to the newly
//! appended tail instead of re-reading and re-parsing the entire file from byte 0.
//! Non-JSONL stores (SQLite `.db`, Gemini `.json`, OpenCode `.db#id`) share the
//! same typed bundle, stat fingerprint, revision counter, and delta tracking.

use std::collections::HashMap;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::UNIX_EPOCH;

use crate::checklist::{self, SessionChecklist};
use crate::cursor_store;
use crate::diffs::{self, CodeDiffRecord};
use crate::drivers::AgentRegistry;
use crate::ir::{TokenUsage, TranscriptMessage, TurnTiming, UsageTurn};
use crate::question::{self, PendingQuestion};
use crate::tools::{
    self, AgyToolAccumulator, ClaudeLikeToolAccumulator, CodexToolAccumulator, ToolUseRecord,
};
use crate::transcript_signals::{self, TranscriptSignals};

const MAX_READ_BYTES: u64 = 64 * 1024 * 1024;
const MAX_DELTA_READ_BYTES: u64 = 32 * 1024 * 1024;

/// Stat fingerprint (inode + mtime + size + optional SQLite WAL mtime/size).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct FileStatFingerprint {
    pub inode: u64,
    pub mtime_ns: u128,
    pub size: u64,
    pub wal_mtime_ns: u128,
    pub wal_size: u64,
}

impl FileStatFingerprint {
    pub fn for_path(path: &Path) -> Option<Self> {
        let actual_path = match path.to_str().and_then(|s| s.split_once('#')) {
            Some((db_part, _)) => Path::new(db_part),
            None => path,
        };
        let meta = std::fs::metadata(actual_path).ok()?;
        #[cfg(unix)]
        let inode = {
            use std::os::unix::fs::MetadataExt;
            meta.ino()
        };
        #[cfg(not(unix))]
        let inode = 0;

        let mtime_ns = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let size = meta.len();

        let wal_path = PathBuf::from(format!("{}-wal", actual_path.display()));
        let companion_meta = std::fs::metadata(&wal_path).ok().or_else(|| {
            crate::transcript_paths::sibling_agy_full_transcript(actual_path)
                .and_then(|full| std::fs::metadata(full).ok())
        });
        let (wal_mtime_ns, wal_size) = match companion_meta {
            Some(wm) => (
                wm.modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_nanos())
                    .unwrap_or(0),
                wm.len(),
            ),
            None => (0, 0),
        };
        Some(Self {
            inode,
            mtime_ns,
            size,
            wal_mtime_ns,
            wal_size,
        })
    }

    pub fn etag(&self) -> String {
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

enum JsonlToolEngine {
    ClaudeLike(ClaudeLikeToolAccumulator),
    Codex(CodexToolAccumulator),
    Agy(AgyToolAccumulator),
}

impl JsonlToolEngine {
    fn for_agent(agent_id: &str, path: &Path) -> Option<Self> {
        match agent_id {
            "claude" => Some(Self::ClaudeLike(ClaudeLikeToolAccumulator::new(path, false))),
            "cursor" => {
                // Only use JSONL tailing when there is no companion SQLite store.db.
                let path_str = path.to_string_lossy();
                if path_str.ends_with(".db")
                    || cursor_store::load_messages_for_transcript(&path_str)
                        .is_some_and(|m| !m.is_empty())
                {
                    None
                } else {
                    Some(Self::ClaudeLike(ClaudeLikeToolAccumulator::new(path, true)))
                }
            }
            "codex" | "traecli" => Some(Self::Codex(CodexToolAccumulator::new())),
            "agy" => Some(Self::Agy(AgyToolAccumulator::with_path(path))),
            _ => None,
        }
    }

    fn feed_json(&mut self, json: &serde_json::Value) -> Vec<usize> {
        match self {
            Self::ClaudeLike(acc) => acc.feed_json(json),
            Self::Codex(acc) => acc.feed_json(json),
            Self::Agy(acc) => acc.feed_json(json),
        }
    }

    fn skip_raw_line(&mut self) {
        if let Self::Codex(acc) = self {
            acc.skip_raw_line();
        }
    }

    fn tools(&self) -> &[ToolUseRecord] {
        match self {
            Self::ClaudeLike(acc) => &acc.tools,
            Self::Codex(acc) => &acc.tools,
            Self::Agy(acc) => &acc.tools,
        }
    }

    fn index_of(&self, tool_id: &str) -> Option<usize> {
        match self {
            Self::ClaudeLike(acc) => acc.index_of(tool_id),
            Self::Codex(acc) => acc.index_of(tool_id),
            Self::Agy(acc) => acc.tools.iter().position(|t| t.id == tool_id),
        }
    }
}

/// Outcome returned when syncing an `IncrementalSessionState` with disk.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AdvanceOutcome {
    /// File stat fingerprint is identical; zero disk reads performed.
    Unchanged,
    /// Append-only delta was read starting from the previous `parsed_offset`.
    Appended {
        revision: u64,
        bytes_read: u64,
        updated_tools: usize,
        diffs_invalidated: bool,
        usage_invalidated: bool,
    },
    /// Full state reset (initial load, truncation, inode replacement, or non-JSONL store).
    Reset { revision: u64 },
}

/// Typed, incrementally-maintained session cache entry for one `(agent_id, path)`.
pub struct IncrementalSessionState {
    canonical_agent: String,
    path: PathBuf,
    fingerprint: Option<FileStatFingerprint>,
    revision: u64,
    reset_revision: u64,

    // Append-only JSONL incremental state.
    jsonl_engine: Option<JsonlToolEngine>,
    parsed_offset: u64,

    // Non-JSONL tools fallback (SQLite Cursor store.db, Gemini JSON, OpenCode SQLite).
    fallback_tools: Option<Vec<ToolUseRecord>>,
    fallback_tool_index: HashMap<String, usize>,

    // Per-item revision stamps for delta queries (`after_revision`).
    tool_revisions: Vec<u64>,
    diffs: Option<Arc<Vec<CodeDiffRecord>>>,
    diff_revisions: Vec<u64>,
    diffs_dirty: bool,

    // Typed lazy slots invalidated only when relevant markers or full resets occur.
    usage: Option<Option<TokenUsage>>,
    usage_dirty: bool,
    usage_turns: Option<(i64, Arc<Vec<UsageTurn>>)>,
    usage_turns_dirty: bool,
    messages: Option<Arc<Vec<TranscriptMessage>>>,
    turn_timings: Option<Arc<Vec<TurnTiming>>>,
    messages_dirty: bool,
    title: Option<Option<String>>,
    title_dirty: bool,
    cwd: Option<Option<String>>,
    cwd_dirty: bool,
    signals: Option<Option<TranscriptSignals>>,
    signals_dirty: bool,
    checklists: Option<Vec<SessionChecklist>>,
    checklist_dirty: bool,
    pending_question: Option<Option<PendingQuestion>>,
    pending_question_dirty: bool,
}

impl IncrementalSessionState {
    pub fn new(canonical_agent: String, path: PathBuf) -> Self {
        Self {
            canonical_agent,
            path,
            fingerprint: None,
            revision: 0,
            reset_revision: 0,
            jsonl_engine: None,
            parsed_offset: 0,
            fallback_tools: None,
            fallback_tool_index: HashMap::new(),
            tool_revisions: Vec::new(),
            diffs: None,
            diff_revisions: Vec::new(),
            diffs_dirty: true,
            usage: None,
            usage_dirty: true,
            usage_turns: None,
            usage_turns_dirty: true,
            messages: None,
            turn_timings: None,
            messages_dirty: true,
            title: None,
            title_dirty: true,
            cwd: None,
            cwd_dirty: true,
            signals: None,
            signals_dirty: true,
            checklists: None,
            checklist_dirty: true,
            pending_question: None,
            pending_question_dirty: true,
        }
    }

    pub fn fingerprint(&self) -> Option<&FileStatFingerprint> {
        self.fingerprint.as_ref()
    }

    pub fn etag(&self) -> Option<String> {
        self.fingerprint.as_ref().map(FileStatFingerprint::etag)
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    pub fn reset_revision(&self) -> u64 {
        self.reset_revision
    }

    pub fn byte_offset(&self) -> u64 {
        self.parsed_offset
    }

    /// Returns true if a client holding `after_revision` can safely receive a delta
    /// rather than a full snapshot.
    pub fn can_serve_delta(&self, after_revision: u64) -> bool {
        after_revision > 0
            && after_revision >= self.reset_revision
            && after_revision <= self.revision
    }

    /// Synchronizes state with the file on disk.
    /// - Returns `AdvanceOutcome::Unchanged` in O(1) if the stat fingerprint matches.
    /// - For append-only JSONL transcripts where `inode` matches and `size > parsed_offset`,
    ///   seeks directly to `parsed_offset` and parses ONLY the newly appended bytes.
    pub fn advance_from_disk(&mut self) -> AdvanceOutcome {
        let next_fp = FileStatFingerprint::for_path(&self.path);
        if next_fp == self.fingerprint && self.revision > 0 {
            return AdvanceOutcome::Unchanged;
        }

        let can_tail = matches!(
            (&self.fingerprint, &next_fp, &self.jsonl_engine),
            (Some(prev), Some(curr), Some(_))
                if prev.inode == curr.inode
                    && curr.size >= self.parsed_offset
                    && self.parsed_offset > 0
                    && (curr.size - self.parsed_offset) <= MAX_DELTA_READ_BYTES
                    && !(curr.size == self.parsed_offset
                        && (prev.wal_mtime_ns != curr.wal_mtime_ns
                            || prev.wal_size != curr.wal_size))
        );

        if can_tail && let Some(curr_fp) = next_fp.clone() {
            let delta_start = self.parsed_offset;
            if let Some((delta_bytes, new_offset)) =
                read_complete_lines_from_offset(&self.path, delta_start)
            {
                self.fingerprint = Some(curr_fp);
                if delta_bytes.is_empty() {
                    // Only a partial trailing line was written so far; keep waiting cleanly.
                    return AdvanceOutcome::Unchanged;
                }

                let bytes_read = delta_bytes.len() as u64;
                let next_rev = self.revision.saturating_add(1);
                let text = String::from_utf8_lossy(&delta_bytes);

                let mut updated_tools = 0usize;
                if let Some(engine) = self.jsonl_engine.as_mut() {
                    for line in text.split('\n') {
                        if line.is_empty() {
                            engine.skip_raw_line();
                            continue;
                        }
                        if let Ok(json) = serde_json::from_str::<serde_json::Value>(line) {
                            let touched = engine.feed_json(&json);
                            let len = engine.tools().len();
                            if self.tool_revisions.len() < len {
                                self.tool_revisions.resize(len, next_rev);
                            }
                            for idx in touched {
                                if idx < self.tool_revisions.len() {
                                    self.tool_revisions[idx] = next_rev;
                                }
                                updated_tools += 1;
                            }
                        } else {
                            engine.skip_raw_line();
                        }
                    }
                }

                self.parsed_offset = new_offset;
                self.revision = next_rev;

                // Fast marker screening avoids re-parsing diffs or usage when the newly
                // appended lines contain only conversation text / read / bash output.
                let diffs_invalidated = contains_any_marker(&delta_bytes, DIFF_MARKERS);
                let usage_invalidated = contains_any_marker(&delta_bytes, USAGE_MARKERS);
                if diffs_invalidated {
                    self.diffs_dirty = true;
                }
                if usage_invalidated {
                    self.usage_dirty = true;
                    self.usage_turns_dirty = true;
                }
                self.messages_dirty = true;
                self.signals_dirty = true;
                if updated_tools > 0 {
                    self.checklist_dirty = true;
                    self.pending_question_dirty = true;
                }
                if self.title.as_ref().is_none_or(Option::is_none) {
                    self.title_dirty = true;
                }
                if self.cwd.as_ref().is_none_or(Option::is_none) {
                    self.cwd_dirty = true;
                }

                return AdvanceOutcome::Appended {
                    revision: next_rev,
                    bytes_read,
                    updated_tools,
                    diffs_invalidated,
                    usage_invalidated,
                };
            }
        }

        // Full reset: initial parse, file truncated/replaced, or non-JSONL store.
        let next_rev = self.revision.saturating_add(1);
        self.fingerprint = next_fp;
        self.revision = next_rev;
        self.reset_revision = next_rev;
        self.parsed_offset = 0;
        self.jsonl_engine = None;
        self.fallback_tools = None;
        self.fallback_tool_index.clear();
        self.tool_revisions.clear();
        self.diffs_dirty = true;
        self.usage_dirty = true;
        self.usage_turns_dirty = true;
        self.messages_dirty = true;
        self.title_dirty = true;
        self.cwd_dirty = true;
        self.signals_dirty = true;
        self.checklist_dirty = true;
        self.pending_question_dirty = true;

        AdvanceOutcome::Reset { revision: next_rev }
    }

    /// Ensures the tools list is populated (using bounded initial parse for JSONL so
    /// subsequent appends tail from `parsed_offset` without re-reading from byte 0).
    pub fn ensure_tools(&mut self) -> &[ToolUseRecord] {
        if self.jsonl_engine.is_some() {
            return self.jsonl_engine.as_ref().unwrap().tools();
        }
        if self.fallback_tools.is_some() {
            return self.fallback_tools.as_deref().unwrap_or(&[]);
        }

        if let Some(mut engine) = JsonlToolEngine::for_agent(&self.canonical_agent, &self.path) {
            if let Some((bytes, offset)) = read_initial_bounded_lines(&self.path) {
                let text = String::from_utf8_lossy(&bytes);
                for line in text.split('\n') {
                    if line.is_empty() {
                        engine.skip_raw_line();
                        continue;
                    }
                    if let Ok(json) = serde_json::from_str::<serde_json::Value>(line) {
                        engine.feed_json(&json);
                    } else {
                        engine.skip_raw_line();
                    }
                }
                self.parsed_offset = offset;
            }
            let count = engine.tools().len();
            self.tool_revisions = vec![self.revision; count];
            self.jsonl_engine = Some(engine);
            return self.jsonl_engine.as_ref().unwrap().tools();
        }

        let parsed = tools::parse_tool_uses(&self.canonical_agent, &self.path);
        self.fallback_tool_index.clear();
        for (idx, item) in parsed.iter().enumerate() {
            self.fallback_tool_index.insert(item.id.clone(), idx);
        }
        self.tool_revisions = vec![self.revision; parsed.len()];
        self.fallback_tools = Some(parsed);
        self.fallback_tools.as_deref().unwrap_or(&[])
    }

    /// Returns tools changed strictly after `after_revision`, along with total count.
    pub fn tools_since(&mut self, after_revision: u64) -> (Vec<&ToolUseRecord>, usize) {
        self.ensure_tools();
        let all = self.tools_slice();
        let total = all.len();
        let mut out = Vec::new();
        for (idx, item) in all.iter().enumerate() {
            let item_rev = self.tool_revisions.get(idx).copied().unwrap_or(self.revision);
            if item_rev > after_revision {
                out.push(item);
            }
        }
        (out, total)
    }

    fn tools_slice(&self) -> &[ToolUseRecord] {
        if let Some(engine) = &self.jsonl_engine {
            engine.tools()
        } else {
            self.fallback_tools.as_deref().unwrap_or(&[])
        }
    }

    /// O(1) lookup of a single tool's output and status for lazy expansion.
    pub fn tool_by_id(&mut self, tool_id: &str) -> Option<&ToolUseRecord> {
        self.ensure_tools();
        if let Some(engine) = &self.jsonl_engine {
            let idx = engine.index_of(tool_id)?;
            engine.tools().get(idx)
        } else {
            let idx = *self.fallback_tool_index.get(tool_id)?;
            self.fallback_tools.as_ref()?.get(idx)
        }
    }

    /// Ensures diffs are up-to-date, preserving prior revision stamps for unchanged diff IDs.
    pub fn ensure_diffs(&mut self) -> Arc<Vec<CodeDiffRecord>> {
        if !self.diffs_dirty
            && let Some(existing) = &self.diffs
        {
            return Arc::clone(existing);
        }
        let next = diffs::parse_diffs(&self.canonical_agent, &self.path);
        let prev_map: HashMap<&str, (&CodeDiffRecord, u64)> = self
            .diffs
            .as_deref()
            .map(|prev| {
                prev.iter()
                    .enumerate()
                    .map(|(i, d)| {
                        let rev = self.diff_revisions.get(i).copied().unwrap_or(self.revision);
                        (d.id.as_str(), (d, rev))
                    })
                    .collect()
            })
            .unwrap_or_default();

        let mut next_revs = Vec::with_capacity(next.len());
        for d in &next {
            if let Some((prev_d, prev_rev)) = prev_map.get(d.id.as_str())
                && *prev_d == d
            {
                next_revs.push(*prev_rev);
            } else {
                next_revs.push(self.revision);
            }
        }
        let arc = Arc::new(next);
        self.diffs = Some(Arc::clone(&arc));
        self.diff_revisions = next_revs;
        self.diffs_dirty = false;
        arc
    }

    /// Returns diffs added or modified strictly after `after_revision`, plus total count.
    pub fn diffs_since(&mut self, after_revision: u64) -> (Vec<CodeDiffRecord>, usize) {
        let all = self.ensure_diffs();
        let total = all.len();
        let mut out = Vec::new();
        for (idx, item) in all.iter().enumerate() {
            let item_rev = self.diff_revisions.get(idx).copied().unwrap_or(self.revision);
            if item_rev > after_revision {
                out.push(item.clone());
            }
        }
        (out, total)
    }

    pub fn ensure_usage(&mut self, registry: &AgentRegistry) -> Option<TokenUsage> {
        if !self.usage_dirty
            && let Some(existing) = &self.usage
        {
            return existing.clone();
        }
        let parsed = registry.parse_token_usage(&self.canonical_agent, &self.path);
        self.usage = Some(parsed.clone());
        self.usage_dirty = false;
        parsed
    }

    pub fn ensure_usage_turns(
        &mut self,
        registry: &AgentRegistry,
        fallback_epoch_secs: f64,
    ) -> Arc<Vec<UsageTurn>> {
        let fallback_bucket = fallback_epoch_secs as i64;
        if !self.usage_turns_dirty
            && let Some((bucket, existing)) = &self.usage_turns
            && *bucket == fallback_bucket
        {
            return Arc::clone(existing);
        }
        let parsed = Arc::new(registry.parse_token_usage_turns(
            &self.canonical_agent,
            &self.path,
            fallback_epoch_secs,
        ));
        self.usage_turns = Some((fallback_bucket, Arc::clone(&parsed)));
        self.usage_turns_dirty = false;
        parsed
    }

    pub fn ensure_messages(&mut self, registry: &AgentRegistry) -> Arc<Vec<TranscriptMessage>> {
        if !self.messages_dirty
            && let Some(existing) = &self.messages
        {
            return Arc::clone(existing);
        }
        let doc = registry.parse_transcript(&self.canonical_agent, &self.path);
        let (msgs, timings) = match doc {
            Some(d) => (Arc::new(d.messages), Arc::new(d.turn_timings)),
            None => (Arc::new(Vec::new()), Arc::new(Vec::new())),
        };
        self.messages = Some(Arc::clone(&msgs));
        self.turn_timings = Some(timings);
        self.messages_dirty = false;
        msgs
    }

    pub fn ensure_turn_timings(&mut self, registry: &AgentRegistry) -> Arc<Vec<TurnTiming>> {
        if !self.messages_dirty
            && let Some(existing) = &self.turn_timings
        {
            return Arc::clone(existing);
        }
        let _ = self.ensure_messages(registry);
        self.turn_timings
            .as_ref()
            .map(Arc::clone)
            .unwrap_or_else(|| Arc::new(Vec::new()))
    }

    pub fn ensure_title(&mut self) -> Option<String> {
        if !self.title_dirty
            && let Some(existing) = &self.title
        {
            return existing.clone();
        }
        let parsed =
            transcript_signals::extract_transcript_title(&self.canonical_agent, &self.path);
        self.title = Some(parsed.clone());
        self.title_dirty = false;
        parsed
    }

    pub fn ensure_cwd(&mut self) -> Option<String> {
        if !self.cwd_dirty
            && let Some(existing) = &self.cwd
        {
            return existing.clone();
        }
        let parsed = transcript_signals::extract_codex_first_line_cwd(&self.path);
        self.cwd = Some(parsed.clone());
        self.cwd_dirty = false;
        parsed
    }

    pub fn ensure_signals(&mut self) -> Option<TranscriptSignals> {
        if !self.signals_dirty
            && let Some(existing) = &self.signals
        {
            return existing.clone();
        }
        let parsed = match self.canonical_agent.as_str() {
            "codex" | "traecli" => transcript_signals::latest_codex_signals_at(&self.path),
            "claude" => transcript_signals::latest_claude_signals_at(&self.path),
            _ => None,
        };
        self.signals = Some(parsed.clone());
        self.signals_dirty = false;
        parsed
    }

    pub fn ensure_checklists(&mut self) -> Vec<SessionChecklist> {
        if !self.checklist_dirty
            && let Some(existing) = &self.checklists
        {
            return existing.clone();
        }
        let agent = self.canonical_agent.clone();
        let path = self.path.clone();
        self.ensure_tools();
        let parsed = checklist::parse_checklists_for_session(&agent, &path, self.tools_slice());
        self.checklists = Some(parsed.clone());
        self.checklist_dirty = false;
        parsed
    }

    pub fn ensure_checklist(&mut self) -> Option<SessionChecklist> {
        self.ensure_checklists().pop()
    }

    pub fn ensure_pending_question(&mut self) -> Option<PendingQuestion> {
        if !self.pending_question_dirty
            && let Some(existing) = &self.pending_question
        {
            return existing.clone();
        }
        self.ensure_tools();
        let parsed = question::extract_pending_question(self.tools_slice());
        self.pending_question = Some(parsed.clone());
        self.pending_question_dirty = false;
        parsed
    }
}

const DIFF_MARKERS: &[&[u8]] = &[
    b"Edit",
    b"Write",
    b"MultiEdit",
    b"NotebookEdit",
    b"apply_patch",
    b"FileChange",
    b"history_mutation",
    b"replace_file_content",
    b"multi_replace_file_content",
    b"write_to_file",
    b"create_file",
    b"delete_file",
    b"edit_file",
    b"str_replace",
    b"call_output",
];

const USAGE_MARKERS: &[&[u8]] = &[
    b"\"usage\"",
    b"token_count",
    b"total_token_usage",
    b"last_token_usage",
    b"usageMetadata",
    b"input_tokens",
    b"output_tokens",
];

fn contains_any_marker(haystack: &[u8], needles: &[&[u8]]) -> bool {
    needles
        .iter()
        .any(|needle| haystack.windows(needle.len()).any(|w| w == *needle))
}

/// Reads from the start (or last `MAX_READ_BYTES` for oversized files) up to the
/// last complete `\n` byte so partial EOF writes remain unconsumed until completed.
fn read_initial_bounded_lines(path: &Path) -> Option<(Vec<u8>, u64)> {
    let mut file = File::open(path).ok()?;
    let size = file.metadata().ok()?.len();
    let mut start_offset = 0u64;
    let mut data = Vec::new();
    if size > MAX_READ_BYTES {
        start_offset = size - MAX_READ_BYTES;
        file.seek(SeekFrom::Start(start_offset)).ok()?;
        file.read_to_end(&mut data).ok()?;
        if let Some(nl) = data.iter().position(|&b| b == b'\n') {
            start_offset += (nl + 1) as u64;
            data.drain(..=nl);
        }
    } else {
        file.read_to_end(&mut data).ok()?;
    }

    if let Some(last_nl) = data.iter().rposition(|&b| b == b'\n') {
        let consumed = last_nl + 1;
        data.truncate(consumed);
        Some((data, start_offset + consumed as u64))
    } else if !data.is_empty() && serde_json::from_slice::<serde_json::Value>(&data).is_ok() {
        // Single complete JSONL line without trailing newline (e.g. finished fixture).
        let len = data.len() as u64;
        Some((data, start_offset + len))
    } else {
        Some((Vec::new(), start_offset))
    }
}

/// Seeks to `offset` and reads only newly appended complete `\n`-terminated lines.
fn read_complete_lines_from_offset(path: &Path, offset: u64) -> Option<(Vec<u8>, u64)> {
    let mut file = File::open(path).ok()?;
    let size = file.metadata().ok()?.len();
    if size <= offset {
        return Some((Vec::new(), offset));
    }
    file.seek(SeekFrom::Start(offset)).ok()?;
    let mut data = Vec::with_capacity((size - offset).min(1024 * 1024) as usize);
    file.read_to_end(&mut data).ok()?;
    if let Some(last_nl) = data.iter().rposition(|&b| b == b'\n') {
        let consumed = last_nl + 1;
        data.truncate(consumed);
        Some((data, offset + consumed as u64))
    } else if !data.is_empty() && serde_json::from_slice::<serde_json::Value>(&data).is_ok() {
        let len = data.len() as u64;
        Some((data, offset + len))
    } else {
        Some((Vec::new(), offset))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn temp_test_dir(prefix: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!("{prefix}-{}-{nanos}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn incremental_claude_tail_matches_full_parse_and_handles_partial_eof() {
        let dir = temp_test_dir("adeck-inc-claude");
        let path = dir.join("session.jsonl");

        let line1 = r#"{"type":"user","uuid":"u1","timestamp":"2026-01-01T00:00:01Z","message":{"role":"user","content":"Check Cargo.toml"}}"#;
        let line2 = r#"{"type":"assistant","uuid":"a1","timestamp":"2026-01-01T00:00:02Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}"#;
        let line3 = r#"{"type":"user","uuid":"u2","timestamp":"2026-01-01T00:00:03Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"Cargo.toml\nsrc"}]}}"#;

        // Write line 1 + line 2 + HALF of line 3 (simulating torn write).
        {
            let mut f = File::create(&path).unwrap();
            writeln!(f, "{line1}").unwrap();
            writeln!(f, "{line2}").unwrap();
            f.write_all(&line3.as_bytes()[..20]).unwrap();
            f.flush().unwrap();
        }

        let mut state = IncrementalSessionState::new("claude".into(), path.clone());
        assert!(matches!(state.advance_from_disk(), AdvanceOutcome::Reset { revision: 1 }));
        let initial_tools = state.ensure_tools().to_vec();
        assert_eq!(initial_tools.len(), 1);
        assert_eq!(initial_tools[0].status, "running");
        assert!(initial_tools[0].output.is_none());
        let rev1 = state.revision();
        let offset1 = state.byte_offset();
        assert!(offset1 > 0);

        // Complete line 3 and append newline.
        {
            let mut f = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
            f.write_all(&line3.as_bytes()[20..]).unwrap();
            writeln!(f).unwrap();
            f.flush().unwrap();
        }

        let outcome = state.advance_from_disk();
        match outcome {
            AdvanceOutcome::Appended {
                revision,
                updated_tools,
                diffs_invalidated,
                ..
            } => {
                assert_eq!(revision, rev1 + 1);
                assert_eq!(updated_tools, 1);
                assert!(!diffs_invalidated, "Bash tool_result should not invalidate diffs");
            }
            other => panic!("expected Appended, got {other:?}"),
        }

        // Delta query since rev1 returns ONLY the updated tool t1!
        let (delta, total) = state.tools_since(rev1);
        assert_eq!(total, 1);
        assert_eq!(delta.len(), 1);
        assert_eq!(delta[0].id, "t1");
        assert_eq!(delta[0].status, "completed");
        assert_eq!(delta[0].output.as_deref(), Some("Cargo.toml\nsrc"));

        // Exact parity with full parse from byte 0.
        let full = tools::parse_tool_uses("claude", &path);
        assert_eq!(state.ensure_tools(), full.as_slice());

        // O(1) lookup by tool_id works.
        assert_eq!(
            state.tool_by_id("t1").and_then(|t| t.output.as_deref()),
            Some("Cargo.toml\nsrc")
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn incremental_codex_tail_and_truncation_reset() {
        let dir = temp_test_dir("adeck-inc-codex");
        let path = dir.join("rollout.jsonl");

        let l1 = r#"{"type":"turn_context","timestamp":"2026-01-01T00:00:01Z","payload":{"turn_id":"turn-1"}}"#;
        let l2 = r#"{"type":"response_item","timestamp":"2026-01-01T00:00:02Z","payload":{"type":"function_call","call_id":"c1","name":"shell","arguments":"{\"cmd\":\"pwd\"}"}}"#;
        let l3 = r#"{"type":"response_item","timestamp":"2026-01-01T00:00:03Z","payload":{"type":"function_call_output","call_id":"c1","output":"ok"}}"#;

        std::fs::write(&path, format!("{l1}\n{l2}\n")).unwrap();
        let mut state = IncrementalSessionState::new("codex".into(), path.clone());
        state.advance_from_disk();
        assert_eq!(state.ensure_tools().len(), 1);
        assert_eq!(state.ensure_tools()[0].status, "running");
        let rev1 = state.revision();

        {
            let mut f = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
            writeln!(f, "{l3}").unwrap();
        }
        assert!(matches!(
            state.advance_from_disk(),
            AdvanceOutcome::Appended { updated_tools: 1, .. }
        ));
        assert!(state.can_serve_delta(rev1));
        assert_eq!(state.ensure_tools(), tools::parse_tool_uses("codex", &path).as_slice());

        // Truncation forces clean Reset and invalidates old delta cursor.
        std::fs::write(&path, format!("{l1}\n")).unwrap();
        assert!(matches!(state.advance_from_disk(), AdvanceOutcome::Reset { .. }));
        assert!(!state.can_serve_delta(rev1));
        assert!(state.ensure_tools().is_empty());

        let _ = std::fs::remove_dir_all(&dir);
    }
}
