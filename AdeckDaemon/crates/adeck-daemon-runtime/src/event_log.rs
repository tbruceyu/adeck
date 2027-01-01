use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use adeck_daemon_core::EventRecord;

/// Default maximum size of a single debug event log file (15 MiB).
pub const DEFAULT_EVENT_LOG_MAX_FILE_BYTES: u64 = 15 * 1024 * 1024;

/// Default number of files in the debug event ring (`events.log`, `events.log.1`, `events.log.2`).
/// Total bounded disk footprint: `3 × 15 MiB = 45 MiB`.
pub const DEFAULT_EVENT_LOG_MAX_FILES: usize = 3;

const ACTIVE_FILENAME: &str = "events.log";
const READ_CHUNK_BYTES: usize = 64 * 1024;

#[cfg(unix)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct FileIdentity {
    dev: u64,
    ino: u64,
}

#[cfg(unix)]
fn file_identity(meta: &fs::Metadata) -> FileIdentity {
    use std::os::unix::fs::MetadataExt;
    FileIdentity {
        dev: meta.dev(),
        ino: meta.ino(),
    }
}

struct WriterState {
    file: Option<File>,
    current_size: u64,
    #[cfg(unix)]
    identity: Option<FileIdentity>,
}

/// Bounded ring-buffer NDJSON debug event log stored inside Cache.
///
/// Writes live events to `<dir>/events.log` and rotates through at most
/// `max_files` files (`events.log`, `events.log.1`, ..., `events.log.{N-1}`),
/// capping each file at `max_file_bytes`. Because it resides in a Cache
/// directory, external cache cleaners or Adeck Disk Cleanup may delete files at
/// any time; the writer detects unlinked/missing files and recreates them
/// transparently.
pub struct RotatingEventLog {
    dir: PathBuf,
    max_file_bytes: u64,
    max_files: usize,
    writer: Mutex<WriterState>,
}

impl RotatingEventLog {
    pub fn new(dir: PathBuf, max_file_bytes: u64, max_files: usize) -> Self {
        let max_file_bytes = max_file_bytes.max(1024);
        let max_files = max_files.max(1);
        let _ = fs::create_dir_all(&dir);
        restrict_dir_permissions(&dir);
        Self {
            dir,
            max_file_bytes,
            max_files,
            writer: Mutex::new(WriterState {
                file: None,
                current_size: 0,
                #[cfg(unix)]
                identity: None,
            }),
        }
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    pub fn max_file_bytes(&self) -> u64 {
        self.max_file_bytes
    }

    pub fn max_files(&self) -> usize {
        self.max_files
    }

    /// Returns whether `name` is one of the ring filenames managed by this log
    /// (`events.log`, `events.log.1`, `events.log.2`, ...).
    pub fn is_managed_filename(&self, name: &str) -> bool {
        if name == ACTIVE_FILENAME {
            return true;
        }
        if let Some(suffix) = name.strip_prefix("events.log.")
            && let Ok(idx) = suffix.parse::<usize>()
        {
            return idx >= 1 && idx < self.max_files;
        }
        false
    }

    /// Returns whether `name` matches the default 3-file event ring names.
    pub fn is_default_ring_filename(name: &str) -> bool {
        matches!(name, "events.log" | "events.log.1" | "events.log.2")
    }

    /// Returns ring slot path: slot `0` is `events.log`, slot `k >= 1` is `events.log.{k}`.
    pub fn slot_path(&self, slot: usize) -> PathBuf {
        if slot == 0 {
            self.dir.join(ACTIVE_FILENAME)
        } else {
            self.dir.join(format!("{ACTIVE_FILENAME}.{slot}"))
        }
    }

    /// Returns all ring file paths from newest (`events.log`) to oldest (`events.log.{N-1}`).
    pub fn ring_paths_newest_first(&self) -> Vec<PathBuf> {
        (0..self.max_files).map(|i| self.slot_path(i)).collect()
    }

    /// Serialize `record` as one compact NDJSON line and append it to the ring.
    pub fn append(&self, record: &EventRecord) -> std::io::Result<()> {
        let mut line = serde_json::to_vec(record)
            .map_err(|err| std::io::Error::new(std::io::ErrorKind::InvalidData, err))?;
        line.push(b'\n');
        self.append_raw_line(&line)
    }

    fn append_raw_line(&self, line: &[u8]) -> std::io::Result<()> {
        let mut state = self.writer.lock().unwrap();
        self.ensure_active_file_open(&mut state)?;

        let line_len = line.len() as u64;
        if state.current_size > 0 && state.current_size.saturating_add(line_len) > self.max_file_bytes
        {
            self.rotate_locked(&mut state)?;
        }

        let file = state
            .file
            .as_mut()
            .expect("ensure_active_file_open guarantees an open file handle");
        file.write_all(line)?;
        state.current_size = state.current_size.saturating_add(line_len);
        Ok(())
    }

    fn ensure_active_file_open(&self, state: &mut WriterState) -> std::io::Result<()> {
        let active_path = self.slot_path(0);

        #[cfg(unix)]
        if state.file.is_some() {
            let still_linked = fs::metadata(&active_path)
                .ok()
                .map(|m| Some(file_identity(&m)) == state.identity)
                .unwrap_or(false);
            if still_linked {
                return Ok(());
            }
            // The cache file or directory was purged externally; drop stale handle and reopen.
            state.file = None;
            state.identity = None;
            state.current_size = 0;
        }

        #[cfg(not(unix))]
        if state.file.is_some() && active_path.exists() {
            return Ok(());
        } else if state.file.is_some() {
            state.file = None;
            state.current_size = 0;
        }

        fs::create_dir_all(&self.dir)?;
        restrict_dir_permissions(&self.dir);
        let file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&active_path)?;
        restrict_file_permissions(&active_path);
        let meta = file.metadata()?;
        state.current_size = meta.len();
        #[cfg(unix)]
        {
            state.identity = Some(file_identity(&meta));
        }
        state.file = Some(file);
        Ok(())
    }

    fn rotate_locked(&self, state: &mut WriterState) -> std::io::Result<()> {
        // Close active descriptor before renaming.
        state.file = None;
        #[cfg(unix)]
        {
            state.identity = None;
        }
        state.current_size = 0;

        if self.max_files <= 1 {
            let active_path = self.slot_path(0);
            let file = OpenOptions::new()
                .create(true)
                .write(true)
                .truncate(true)
                .open(&active_path)?;
            restrict_file_permissions(&active_path);
            #[cfg(unix)]
            if let Ok(meta) = file.metadata() {
                state.identity = Some(file_identity(&meta));
            }
            state.file = Some(file);
            return Ok(());
        }

        let oldest = self.slot_path(self.max_files - 1);
        if oldest.exists() {
            let _ = fs::remove_file(&oldest);
        }

        for idx in (1..self.max_files).rev() {
            let src = self.slot_path(idx - 1);
            let dst = self.slot_path(idx);
            if src.exists() {
                fs::rename(&src, &dst)?;
            }
        }

        fs::create_dir_all(&self.dir)?;
        let active_path = self.slot_path(0);
        let file = OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&active_path)?;
        restrict_file_permissions(&active_path);
        #[cfg(unix)]
        if let Ok(meta) = file.metadata() {
            state.identity = Some(file_identity(&meta));
        }
        state.file = Some(file);
        Ok(())
    }

    /// Safely remove or truncate a single managed event log file (for Disk Cleanup).
    /// Returns the number of bytes reclaimed.
    pub fn remove_file(&self, filename: &str) -> std::io::Result<u64> {
        if !self.is_managed_filename(filename) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                format!("unsupported event cache filename: {filename}"),
            ));
        }
        let mut state = self.writer.lock().unwrap();
        let path = self.dir.join(filename);
        let meta = fs::symlink_metadata(&path)?;
        if meta.file_type().is_symlink() || !meta.is_file() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::NotFound,
                "event cache file not found",
            ));
        }
        let bytes = meta.len();
        if filename == ACTIVE_FILENAME {
            state.file = None;
            #[cfg(unix)]
            {
                state.identity = None;
            }
            state.current_size = 0;
            // Remove the active file so Disk Cleanup reclaims 100% immediately;
            // the next append recreates `events.log` transparently.
            fs::remove_file(&path)?;
        } else {
            fs::remove_file(&path)?;
        }
        Ok(bytes)
    }

    /// Read the most recent `limit` valid `EventRecord` entries chronologically
    /// (oldest to newest) by scanning backwards from the newest ring slot.
    pub fn read_tail(&self, limit: usize) -> Vec<EventRecord> {
        if limit == 0 {
            return Vec::new();
        }
        let mut newest_first = self.read_recent_matching(limit, |_| true, |_| true);
        newest_first.reverse();
        newest_first
    }

    /// Read up to `limit` events with `seq > since_seq` in chronological order
    /// (oldest to newest), scanning backwards until `seq <= since_seq` is hit.
    pub fn read_since_seq(&self, since_seq: i64, limit: usize) -> Vec<EventRecord> {
        if limit == 0 {
            return Vec::new();
        }
        let mut matched_newest_first = Vec::new();
        let mut hit_boundary = false;

        for path in self.ring_paths_newest_first() {
            if hit_boundary {
                break;
            }
            let _ = scan_lines_backwards(&path, |line| {
                if let Ok(rec) = serde_json::from_str::<EventRecord>(line) {
                    if rec.seq <= since_seq {
                        hit_boundary = true;
                        return false;
                    }
                    matched_newest_first.push(rec);
                }
                true
            });
        }

        matched_newest_first.reverse();
        matched_newest_first.truncate(limit);
        matched_newest_first
    }

    /// Read up to `limit` newest-first `EventRecord` entries matching both a fast
    /// raw-line prefilter (before JSON parsing) and a parsed record predicate.
    pub fn read_recent_matching<L, P>(
        &self,
        limit: usize,
        mut line_prefilter: L,
        mut predicate: P,
    ) -> Vec<EventRecord>
    where
        L: FnMut(&str) -> bool,
        P: FnMut(&EventRecord) -> bool,
    {
        if limit == 0 {
            return Vec::new();
        }
        let mut out = Vec::with_capacity(limit.min(512));
        for path in self.ring_paths_newest_first() {
            if out.len() >= limit {
                break;
            }
            let _ = scan_lines_backwards(&path, |line| {
                if !line_prefilter(line) {
                    return true;
                }
                if let Ok(rec) = serde_json::from_str::<EventRecord>(line)
                    && predicate(&rec)
                {
                    out.push(rec);
                    if out.len() >= limit {
                        return false;
                    }
                }
                true
            });
        }
        out
    }
}

/// Scans an NDJSON file backwards from EOF in bounded 64 KiB chunks, invoking
/// `on_line` for each non-empty trimmed line from newest to oldest. Stops early
/// when `on_line` returns `false`.
fn scan_lines_backwards<F>(path: &Path, mut on_line: F) -> std::io::Result<()>
where
    F: FnMut(&str) -> bool,
{
    let mut file = match File::open(path) {
        Ok(f) => f,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(err) => return Err(err),
    };
    let mut remaining = file.metadata()?.len();
    if remaining == 0 {
        return Ok(());
    }

    // `carry` holds the prefix fragment from the previous (later-in-file) chunk
    // in normal forward byte order.
    let mut carry: Vec<u8> = Vec::new();
    let mut buf = vec![0u8; READ_CHUNK_BYTES];

    while remaining > 0 {
        let to_read = remaining.min(READ_CHUNK_BYTES as u64) as usize;
        remaining -= to_read as u64;
        file.seek(SeekFrom::Start(remaining))?;
        file.read_exact(&mut buf[..to_read])?;

        // Concatenate current chunk with carry so lines spanning chunk boundaries
        // are reassembled cleanly.
        let combined_len = to_read + carry.len();
        let mut combined = Vec::with_capacity(combined_len);
        combined.extend_from_slice(&buf[..to_read]);
        combined.extend_from_slice(&carry);
        carry.clear();

        let mut end = combined.len();
        let mut pos = end;
        while pos > 0 {
            pos -= 1;
            if combined[pos] == b'\n' {
                let slice = &combined[pos + 1..end];
                if !slice.is_empty()
                    && let Ok(text) = std::str::from_utf8(slice)
                {
                    let trimmed = text.trim();
                    if !trimmed.is_empty() && !on_line(trimmed) {
                        return Ok(());
                    }
                }
                end = pos;
            }
        }

        if remaining == 0 {
            // Emit the very first line of the file.
            let slice = &combined[..end];
            if !slice.is_empty()
                && let Ok(text) = std::str::from_utf8(slice)
            {
                let trimmed = text.trim();
                if !trimmed.is_empty() {
                    let _ = on_line(trimmed);
                }
            }
        } else {
            carry.extend_from_slice(&combined[..end]);
        }
    }

    Ok(())
}

fn restrict_dir_permissions(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o700));
    }
    #[cfg(not(unix))]
    let _ = path;
}

fn restrict_file_permissions(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    }
    #[cfg(not(unix))]
    let _ = path;
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Utc;
    use uuid::Uuid;

    fn sample_record(seq: i64, event_type: &str, payload_pad: usize) -> EventRecord {
        EventRecord {
            seq,
            event_type: event_type.to_string(),
            session_id: Some("sess-1".to_string()),
            dispatch_id: None,
            target_id: Some("local".to_string()),
            payload: serde_json::json!({
                "seq": seq,
                "pad": "x".repeat(payload_pad),
            }),
            created_at: Utc::now(),
        }
    }

    #[test]
    fn rotates_within_three_file_ring_and_bounds_disk_usage() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-event-ring-{}",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        // Small 2 KiB cap per file, 3 files total (events.log, .1, .2)
        let log = RotatingEventLog::new(tmp.clone(), 2048, 3);

        for seq in 1..=60 {
            log.append(&sample_record(seq, "hook.event", 180)).unwrap();
        }

        // Only 3 ring files may exist; no events.log.3 overflow.
        assert!(log.slot_path(0).exists());
        assert!(log.slot_path(1).exists());
        assert!(log.slot_path(2).exists());
        assert!(!log.slot_path(3).exists());

        for slot in 0..3 {
            let sz = fs::metadata(log.slot_path(slot)).unwrap().len();
            assert!(
                sz <= 2048,
                "slot {slot} size {sz} exceeded 2048 byte ring cap"
            );
        }

        // Tail reading spans rotated files in exact chronological order.
        let tail = log.read_tail(12);
        assert_eq!(tail.len(), 12);
        assert_eq!(tail.first().unwrap().seq, 49);
        assert_eq!(tail.last().unwrap().seq, 60);

        // read_since_seq returns records strictly after the cursor across file boundaries.
        let since = log.read_since_seq(50, 100);
        let seqs: Vec<i64> = since.iter().map(|r| r.seq).collect();
        assert_eq!(seqs, (51..=60).collect::<Vec<_>>());

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn recovers_transparently_when_cache_dir_is_deleted_while_running() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-event-purge-{}",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        let log = RotatingEventLog::new(tmp.clone(), 4096, 3);

        log.append(&sample_record(1, "turn.started", 16)).unwrap();
        assert!(log.slot_path(0).exists());

        // Simulate macOS or Disk Cleanup purging the entire Cache directory.
        fs::remove_dir_all(&tmp).unwrap();
        assert!(!tmp.exists());
        assert!(log.read_tail(10).is_empty());

        // Next write must recreate the directory & file instead of writing to an unlinked inode.
        log.append(&sample_record(2, "turn.completed", 16)).unwrap();
        assert!(log.slot_path(0).exists());
        let tail = log.read_tail(10);
        assert_eq!(tail.len(), 1);
        assert_eq!(tail[0].seq, 2);

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn remove_file_reclaims_active_and_rotated_files_cleanly() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-event-rm-{}",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        let log = RotatingEventLog::new(tmp.clone(), 1024, 3);
        for seq in 1..=20 {
            log.append(&sample_record(seq, "hook.event", 120)).unwrap();
        }
        assert!(log.slot_path(0).exists());
        assert!(log.slot_path(1).exists());

        let freed1 = log.remove_file("events.log.1").unwrap();
        assert!(freed1 > 0);
        assert!(!log.slot_path(1).exists());

        let freed0 = log.remove_file("events.log").unwrap();
        assert!(freed0 > 0);
        assert!(!log.slot_path(0).exists());

        if log.slot_path(2).exists() {
            let freed2 = log.remove_file("events.log.2").unwrap();
            assert!(freed2 > 0);
            assert!(!log.slot_path(2).exists());
        }

        // Reject path traversal or unknown filenames.
        assert!(log.remove_file("../state.db").is_err());
        assert!(log.remove_file("events.log.9").is_err());

        // Subsequent writes work immediately after removing all ring files.
        log.append(&sample_record(21, "turn.started", 16)).unwrap();
        let tail = log.read_tail(5);
        assert_eq!(tail.len(), 1);
        assert_eq!(tail[0].seq, 21);

        let _ = fs::remove_dir_all(&tmp);
    }
}
