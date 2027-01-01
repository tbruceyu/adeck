use std::io::{BufRead, BufReader, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use rusqlite::{Connection, OpenFlags};

use crate::project_catalog::{
    equivalent_project_keys, equivalent_project_paths, normalize_project_key,
    scan_local_cli_sessions,
};
use crate::session_store::AgentSessionStore;

/// Returns Antigravity's untruncated `transcript_full.jsonl` when present in
/// `logs_dir`, falling back to the compact `transcript.jsonl`.
pub fn preferred_agy_transcript_path(logs_dir: &Path) -> PathBuf {
    let full = logs_dir.join("transcript_full.jsonl");
    if full.is_file() {
        full
    } else {
        logs_dir.join("transcript.jsonl")
    }
}

/// Returns the sibling `transcript_full.jsonl` path when `path` points to a
/// compact Antigravity `transcript.jsonl` and the sibling full log exists.
pub fn sibling_agy_full_transcript(path: &Path) -> Option<PathBuf> {
    if path.file_name().and_then(|n| n.to_str()) != Some("transcript.jsonl") {
        return None;
    }
    let full = path.with_file_name("transcript_full.jsonl");
    full.is_file().then_some(full)
}

/// Returns true when an Antigravity transcript JSON line reports any of
/// `fields` in its `"truncated_fields"` array.
pub(crate) fn json_has_truncated_field(json: &serde_json::Value, fields: &[&str]) -> bool {
    json.get("truncated_fields")
        .and_then(|v| v.as_array())
        .is_some_and(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str())
                .any(|f| fields.contains(&f))
        })
}

/// Returns true when `text` contains an Antigravity compact-log truncation
/// marker such as `<truncated 1938 bytes>`.
pub(crate) fn text_contains_truncation_marker(text: &str) -> bool {
    let mut rest = text;
    while let Some(idx) = rest.find("<truncated ") {
        let after = &rest[idx + "<truncated ".len()..];
        if let Some(end) = after.find(" bytes>") {
            let digits = &after[..end];
            if !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit()) {
                return true;
            }
        }
        rest = after;
    }
    false
}

/// Forward-scanning cursor over Antigravity's sibling `transcript_full.jsonl`
/// used to recover untruncated steps when a caller reads `transcript.jsonl`.
///
/// Steps in both logs are appended in monotonically increasing `step_index`
/// order, so resuming from the previous match offset recovers any number of
/// truncated steps in O(N) total I/O with O(1) retained memory.
#[derive(Default)]
pub(crate) struct AgyFullStepCursor {
    full_path: Option<PathBuf>,
    offset: u64,
    last_step: Option<i64>,
}

impl AgyFullStepCursor {
    pub(crate) fn new(transcript_path: &Path) -> Self {
        let full_path = (transcript_path.file_name().and_then(|n| n.to_str())
            == Some("transcript.jsonl"))
        .then(|| transcript_path.with_file_name("transcript_full.jsonl"));
        Self {
            full_path,
            offset: 0,
            last_step: None,
        }
    }

    pub(crate) fn load_step(&mut self, step_index: i64) -> Option<serde_json::Value> {
        let full_path = self.full_path.as_deref()?;
        let start_offset = if self.last_step.is_some_and(|prev| step_index < prev) {
            0
        } else {
            self.offset
        };
        if let Some((val, next_offset)) = scan_agy_step_from(full_path, start_offset, step_index) {
            self.offset = next_offset;
            self.last_step = Some(step_index);
            return Some(val);
        }
        if start_offset > 0
            && let Some((val, next_offset)) = scan_agy_step_from(full_path, 0, step_index)
        {
            self.offset = next_offset;
            self.last_step = Some(step_index);
            return Some(val);
        }
        None
    }
}

fn scan_agy_step_from(
    full_path: &Path,
    start_offset: u64,
    step_index: i64,
) -> Option<(serde_json::Value, u64)> {
    let mut file = std::fs::File::open(full_path).ok()?;
    if start_offset > 0 && file.seek(SeekFrom::Start(start_offset)).is_err() {
        return None;
    }
    let mut reader = BufReader::new(file);
    let mut cursor = start_offset;
    let needle_compact = format!("\"step_index\":{step_index}");
    let needle_spaced = format!("\"step_index\": {step_index}");
    let mut buf = String::new();
    loop {
        buf.clear();
        let bytes = reader.read_line(&mut buf).ok()?;
        if bytes == 0 {
            break;
        }
        cursor = cursor.saturating_add(bytes as u64);
        if !buf.contains(&needle_compact) && !buf.contains(&needle_spaced) {
            continue;
        }
        let Ok(obj) = serde_json::from_str::<serde_json::Value>(&buf) else {
            continue;
        };
        if obj.get("step_index").and_then(|v| v.as_i64()) == Some(step_index) {
            return Some((obj, cursor));
        }
    }
    None
}

/// Normalizes any CLI agent ID or alias (hook source, desktop id, binary name)
/// to the canonical desktop/transcript provider key used across `adeck-agent-core`.
pub fn canonical_transcript_provider(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        "claude" | "claude-code" | "claudecode" => "claude".to_string(),
        "codex" | "codex-cli" | "openai-codex" => "codex".to_string(),
        "traecli" | "trae" | "traecn" | "traex" | "trae-cli" => "traecli".to_string(),
        "cursor" | "cursor-cli" | "cursor-agent" | "agent" => "cursor".to_string(),
        "agy" | "antigravity" | "google-antigravity" | "antigravity-cli" | "antigravity-ide"
        | "googleantigravity" => "agy".to_string(),
        "gemini" | "gemini-cli" => "gemini".to_string(),
        "opencode" | "open-code" | "opencode-cli" => "opencode".to_string(),
        other => other.to_string(),
    }
}

/// Locates an underlying CLI's on-disk transcript path for a session, checking isolated
/// AdeckDaemon runtime homes first before falling back to standard CLI home directories.
pub fn locate_underlying_cli_transcript(
    executor_id: &str,
    cli_session_id: &str,
    workspace_path: Option<&str>,
    adeck_daemon_data_dir: &Path,
    home_dir: &Path,
) -> Option<String> {
    let cli_session_id = cli_session_id.trim();
    if cli_session_id.is_empty()
        || cli_session_id.contains('/')
        || cli_session_id.contains('\\')
        || cli_session_id.contains("..")
    {
        return None;
    }

    let canonical = canonical_transcript_provider(executor_id);
    let runtime_homes_root = adeck_daemon_data_dir.join("runtime-homes");
    let coord_subdir_names: Vec<String> = match canonical.as_str() {
        "claude" => vec!["coord-claude".to_string()],
        "cursor" => vec![
            "coord-cursor".to_string(),
            "coord-cursor-agent".to_string(),
            "coord-cursor-cli".to_string(),
        ],
        "codex" => vec!["coord-codex".to_string()],
        "traecli" => vec!["coord-traecli".to_string(), "coord-traex".to_string()],
        "agy" => vec![
            "coord-agy".to_string(),
            "coord-google-antigravity".to_string(),
        ],
        "gemini" => vec!["coord-gemini".to_string()],
        "opencode" => vec!["coord-opencode".to_string()],
        other => vec![format!("coord-{other}")],
    };

    let mut isolated_state_roots: Vec<PathBuf> = Vec::new();
    if let Ok(entries) = std::fs::read_dir(&runtime_homes_root) {
        for entry in entries.flatten() {
            let hash_dir = entry.path();
            if !hash_dir.is_dir() {
                continue;
            }
            for coord_name in &coord_subdir_names {
                let state_dir = hash_dir.join(coord_name).join("state");
                if state_dir.is_dir() {
                    isolated_state_roots.push(state_dir);
                }
            }
        }
    }

    match canonical.as_str() {
        "claude" => {
            for state_root in &isolated_state_roots {
                if let Some(hit) = search_claude_projects(
                    &state_root.join("projects"),
                    cli_session_id,
                    workspace_path,
                ) {
                    return Some(hit);
                }
            }
            search_claude_projects(
                &home_dir.join(".claude/projects"),
                cli_session_id,
                workspace_path,
            )
        }
        "cursor" => {
            for state_root in &isolated_state_roots {
                if let Some(hit) = search_cursor_state(state_root, cli_session_id, workspace_path) {
                    return Some(hit);
                }
            }
            search_cursor_state(&home_dir.join(".cursor"), cli_session_id, workspace_path)
        }
        "agy" => {
            for state_root in &isolated_state_roots {
                let logs_dir = state_root
                    .join("brain")
                    .join(cli_session_id)
                    .join(".system_generated/logs");
                let candidate = preferred_agy_transcript_path(&logs_dir);
                if candidate.is_file() {
                    return Some(candidate.to_string_lossy().into_owned());
                }
            }
            let default_logs_dir = home_dir
                .join(".gemini/antigravity-cli/brain")
                .join(cli_session_id)
                .join(".system_generated/logs");
            let default_candidate = preferred_agy_transcript_path(&default_logs_dir);
            if default_candidate.is_file() {
                Some(default_candidate.to_string_lossy().into_owned())
            } else {
                None
            }
        }
        "codex" | "traecli" => {
            for state_root in &isolated_state_roots {
                if let Some(hit) =
                    search_rollout_sessions(&state_root.join("sessions"), cli_session_id)
                {
                    return Some(hit);
                }
            }
            let default_home = std::env::var("HOME").ok().map(PathBuf::from);
            let env_override = if default_home.as_deref() == Some(home_dir) {
                let env_key = if canonical == "codex" {
                    "CODEX_HOME"
                } else {
                    "TRAE_CLI_HOME"
                };
                std::env::var(env_key)
                    .ok()
                    .map(|raw| raw.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .map(|raw| {
                        if raw == "~" {
                            home_dir.to_path_buf()
                        } else if let Some(rest) = raw.strip_prefix("~/") {
                            home_dir.join(rest)
                        } else {
                            PathBuf::from(raw)
                        }
                    })
            } else {
                None
            };
            if let Some(ref custom_home) = env_override
                && let Some(hit) =
                    search_rollout_sessions(&custom_home.join("sessions"), cli_session_id)
            {
                return Some(hit);
            }
            let base = if canonical == "codex" {
                home_dir.join(".codex/sessions")
            } else {
                home_dir.join(".trae/cli/sessions")
            };
            search_rollout_sessions(&base, cli_session_id)
        }
        "gemini" => {
            for state_root in &isolated_state_roots {
                if let Some(hit) = search_gemini_sessions(&state_root.join("tmp"), cli_session_id) {
                    return Some(hit);
                }
            }
            search_gemini_sessions(&home_dir.join(".gemini/tmp"), cli_session_id)
        }
        "opencode" => {
            for state_root in &isolated_state_roots {
                if let Some(hit) =
                    search_opencode_session(&state_root.join("opencode.db"), cli_session_id)
                {
                    return Some(hit);
                }
            }
            search_opencode_session(
                &home_dir.join(".local/share/opencode/opencode.db"),
                cli_session_id,
            )
        }
        _ => None,
    }
}

/// Locates the most recent local CLI session transcript for `(executor_id, workspace_path)`.
/// Intended ONLY for explicit latest-session resume flags (`--continue`, `-c`, `resume --last`,
/// `--resume latest`) — never call heuristically for fresh sessions without a resume flag.
pub fn locate_latest_cli_transcript(
    executor_id: &str,
    workspace_path: &str,
    home_dir: &Path,
    store: &AgentSessionStore,
) -> Option<(String, String)> {
    let target_keys = equivalent_project_keys(workspace_path);
    if target_keys.is_empty() {
        return None;
    }
    let canonical = canonical_transcript_provider(executor_id);
    let sessions = scan_local_cli_sessions(home_dir, store);
    sessions
        .into_iter()
        .find(|s| {
            s.provider == canonical
                && (target_keys.contains(&s.canonical_key)
                    || target_keys.contains(&normalize_project_key(&s.workspace_path)))
        })
        .map(|s| (s.session_id, s.transcript_path))
}

fn search_claude_projects(
    projects_root: &Path,
    cli_session_id: &str,
    workspace_path: Option<&str>,
) -> Option<String> {
    if let Some(ws) = workspace_path.filter(|s| !s.is_empty()) {
        for candidate_ws in equivalent_project_paths(ws) {
            let encoded = candidate_ws.replace(['/', '.', '_'], "-");
            let direct = projects_root
                .join(encoded)
                .join(format!("{cli_session_id}.jsonl"));
            if direct.is_file() {
                return Some(direct.to_string_lossy().into_owned());
            }
        }
    }
    if let Ok(entries) = std::fs::read_dir(projects_root) {
        for entry in entries.flatten() {
            let candidate = entry.path().join(format!("{cli_session_id}.jsonl"));
            if candidate.is_file() {
                return Some(candidate.to_string_lossy().into_owned());
            }
        }
    }
    None
}

fn search_cursor_state(
    state_root: &Path,
    cli_session_id: &str,
    workspace_path: Option<&str>,
) -> Option<String> {
    let projects_root = state_root.join("projects");
    if let Some(ws) = workspace_path.filter(|s| !s.is_empty()) {
        // Cursor project directories encode leading slash stripped + `/` / `.` / `_` -> `-`.
        for candidate_ws in equivalent_project_paths(ws) {
            let encoded_with_leading = candidate_ws.replace(['/', '.', '_'], "-");
            let encoded_trimmed = encoded_with_leading.trim_start_matches('-');
            for encoded in [encoded_trimmed, encoded_with_leading.as_str()] {
                if encoded.is_empty() {
                    continue;
                }
                let base = projects_root.join(encoded).join("agent-transcripts");
                let nested = base
                    .join(cli_session_id)
                    .join(format!("{cli_session_id}.jsonl"));
                if nested.is_file() {
                    return Some(nested.to_string_lossy().into_owned());
                }
                let flat = base.join(format!("{cli_session_id}.jsonl"));
                if flat.is_file() {
                    return Some(flat.to_string_lossy().into_owned());
                }
            }
        }
    }
    if let Ok(entries) = std::fs::read_dir(&projects_root) {
        for entry in entries.flatten() {
            let base = entry.path().join("agent-transcripts");
            let nested = base
                .join(cli_session_id)
                .join(format!("{cli_session_id}.jsonl"));
            if nested.is_file() {
                return Some(nested.to_string_lossy().into_owned());
            }
            let flat = base.join(format!("{cli_session_id}.jsonl"));
            if flat.is_file() {
                return Some(flat.to_string_lossy().into_owned());
            }
        }
    }
    let chats_root = state_root.join("chats");
    if let Ok(entries) = std::fs::read_dir(&chats_root) {
        for entry in entries.flatten() {
            let candidate = entry.path().join(cli_session_id).join("store.db");
            if candidate.is_file() {
                return Some(candidate.to_string_lossy().into_owned());
            }
        }
    }
    None
}

fn search_rollout_sessions(sessions_root: &Path, cli_session_id: &str) -> Option<String> {
    if !sessions_root.is_dir() {
        return None;
    }
    let suffix = format!("{cli_session_id}.jsonl");
    let mut stack: Vec<(PathBuf, usize)> = vec![(sessions_root.to_path_buf(), 0)];
    while let Some((dir, depth)) = stack.pop() {
        if depth > 5 {
            continue;
        }
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        let mut subdirs: Vec<PathBuf> = Vec::new();
        let mut files: Vec<PathBuf> = Vec::new();
        for entry in entries.flatten() {
            let path = entry.path();
            if let Some(name) = path.file_name().and_then(|s| s.to_str())
                && name.starts_with('.')
            {
                continue;
            }
            if path.is_dir() {
                subdirs.push(path);
            } else {
                files.push(path);
            }
        }
        // Check newest files first (rollout filenames sort lexicographically by timestamp).
        files.sort_by(|a, b| b.file_name().cmp(&a.file_name()));
        for path in files {
            if let Some(name) = path.file_name().and_then(|s| s.to_str())
                && name.ends_with(".jsonl")
                && (name.ends_with(&suffix) || name.contains(cli_session_id))
            {
                return Some(path.to_string_lossy().into_owned());
            }
        }
        // Push subdirs in ascending order so LIFO pops the newest date folder first.
        subdirs.sort();
        for sub in subdirs {
            stack.push((sub, depth + 1));
        }
    }
    None
}

fn search_gemini_sessions(tmp_root: &Path, cli_session_id: &str) -> Option<String> {
    if !tmp_root.is_dir() {
        return None;
    }
    let exact_name = if cli_session_id.starts_with("session-") {
        format!("{cli_session_id}.json")
    } else {
        format!("session-{cli_session_id}.json")
    };
    let suffix = format!("{cli_session_id}.json");
    let Ok(projects) = std::fs::read_dir(tmp_root) else {
        return None;
    };
    for project in projects.flatten() {
        let chats = project.path().join("chats");
        if !chats.is_dir() {
            continue;
        }
        let direct = chats.join(&exact_name);
        if direct.is_file() {
            return Some(direct.to_string_lossy().into_owned());
        }
        if let Ok(files) = std::fs::read_dir(&chats) {
            for file in files.flatten() {
                let path = file.path();
                if path.is_file()
                    && path
                        .file_name()
                        .and_then(|s| s.to_str())
                        .is_some_and(|n| n.ends_with(&suffix))
                {
                    return Some(path.to_string_lossy().into_owned());
                }
            }
        }
    }
    None
}

fn search_opencode_session(db_path: &Path, cli_session_id: &str) -> Option<String> {
    if !db_path.is_file() {
        return None;
    }
    let conn = Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()?;
    let exists: i64 = conn
        .query_row(
            "SELECT COUNT(1) FROM session WHERE id = ?1",
            [cli_session_id],
            |row| row.get(0),
        )
        .ok()?;
    if exists > 0 {
        Some(format!("{}#{cli_session_id}", db_path.display()))
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canonical_provider_maps_aliases_and_locates_agy_and_gemini() {
        assert_eq!(canonical_transcript_provider("google-antigravity"), "agy");
        assert_eq!(canonical_transcript_provider("cursor-cli"), "cursor");
        assert_eq!(canonical_transcript_provider("traecn"), "traecli");

        let tmp = std::env::temp_dir().join(format!(
            "adeck-transcript-paths-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&tmp);
        let agy_dir = tmp.join(".gemini/antigravity-cli/brain/8f805087-test/.system_generated/logs");
        std::fs::create_dir_all(&agy_dir).unwrap();
        let agy_file = agy_dir.join("transcript.jsonl");
        std::fs::write(&agy_file, "{}\n").unwrap();

        let gemini_dir = tmp.join(".gemini/tmp/proj-a/chats");
        std::fs::create_dir_all(&gemini_dir).unwrap();
        let gemini_file = gemini_dir.join("session-gem-123.json");
        std::fs::write(&gemini_file, "{}").unwrap();

        let found_agy = locate_underlying_cli_transcript(
            "google-antigravity",
            "8f805087-test",
            None,
            &tmp.join("daemon"),
            &tmp,
        );
        assert_eq!(found_agy.as_deref(), Some(agy_file.to_str().unwrap()));

        // Prefer sibling `transcript_full.jsonl` when present.
        let agy_full_file = agy_dir.join("transcript_full.jsonl");
        std::fs::write(
            &agy_full_file,
            concat!(
                r#"{"step_index":1,"type":"USER_INPUT","content":"hello"}"#,
                "\n",
                r#"{"step_index":2,"type":"PLANNER_RESPONSE","content":"full reply"}"#,
                "\n"
            ),
        )
        .unwrap();
        let found_agy_full = locate_underlying_cli_transcript(
            "google-antigravity",
            "8f805087-test",
            None,
            &tmp.join("daemon"),
            &tmp,
        );
        assert_eq!(
            found_agy_full.as_deref(),
            Some(agy_full_file.to_str().unwrap())
        );

        let mut cursor = AgyFullStepCursor::new(&agy_file);
        assert_eq!(
            cursor
                .load_step(2)
                .and_then(|v| v.get("content").and_then(|c| c.as_str()).map(str::to_string)),
            Some("full reply".to_string())
        );
        // Out-of-order lookup rewinds cleanly.
        assert_eq!(
            cursor
                .load_step(1)
                .and_then(|v| v.get("content").and_then(|c| c.as_str()).map(str::to_string)),
            Some("hello".to_string())
        );
        assert!(text_contains_truncation_marker("foo <truncated 1938 bytes> bar"));
        assert!(!text_contains_truncation_marker("foo <truncated N bytes> bar"));

        let found_gemini = locate_underlying_cli_transcript(
            "gemini",
            "gem-123",
            None,
            &tmp.join("daemon"),
            &tmp,
        );
        assert_eq!(found_gemini.as_deref(), Some(gemini_file.to_str().unwrap()));

        // Reject path traversal in session IDs.
        assert!(
            locate_underlying_cli_transcript("agy", "../evil", None, &tmp.join("daemon"), &tmp)
                .is_none()
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
