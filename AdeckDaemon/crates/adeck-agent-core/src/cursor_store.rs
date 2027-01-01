use std::fs;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};

use crate::prompt_helpers::strip_prompt_wrappers;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CursorStoreFreshness {
    pub latest_modified_secs: f64,
    pub total_bytes: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CursorStoreMessage {
    pub role: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub content: serde_json::Value,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CursorContextUsage {
    pub used_tokens: u64,
    pub window_limit: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_used_model: Option<String>,
}

/// Locates Cursor's `store.db` SQLite database corresponding to a transcript path or session ID.
pub fn store_db_path(transcript_path: &str, session_id: Option<&str>) -> Option<PathBuf> {
    if !transcript_path.is_empty() {
        let p = Path::new(transcript_path);
        if p.file_name().and_then(|n| n.to_str()) == Some("store.db") {
            return p.is_file().then(|| p.to_path_buf());
        }
    }

    let resolved_session_id = session_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .or_else(|| {
            if transcript_path.is_empty() {
                None
            } else {
                Path::new(transcript_path)
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .map(ToString::to_string)
            }
        })?;
    if resolved_session_id.is_empty() {
        return None;
    }

    let chats_root = if let Some(idx) = transcript_path.rfind("/.cursor/") {
        PathBuf::from(format!("{}chats", &transcript_path[..idx + "/.cursor/".len()]))
    } else if let Some(idx) = transcript_path.rfind("/state/projects/") {
        PathBuf::from(format!("{}/state/chats", &transcript_path[..idx]))
    } else {
        let home = std::env::var("HOME").ok()?;
        PathBuf::from(home).join(".cursor/chats")
    };

    let entries = fs::read_dir(&chats_root).ok()?;
    for entry in entries.flatten() {
        let candidate = entry
            .path()
            .join(&resolved_session_id)
            .join("store.db");
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

/// Returns a lightweight modification stamp across `store.db` and its active
/// `-wal` journal so callers notice live mid-turn updates immediately.
pub fn store_freshness(db_path: &Path) -> Option<CursorStoreFreshness> {
    let wal_path = PathBuf::from(format!("{}-wal", db_path.display()));
    let mut latest: Option<f64> = None;
    let mut total_bytes: u64 = 0;

    for candidate in [db_path, wal_path.as_path()] {
        let Ok(meta) = fs::metadata(candidate) else {
            continue;
        };
        if let Ok(modified) = meta.modified()
            && let Ok(dur) = modified.duration_since(UNIX_EPOCH)
        {
            let secs = dur.as_secs_f64();
            latest = Some(latest.map_or(secs, |prev| prev.max(secs)));
        }
        total_bytes = total_bytes.saturating_add(meta.len());
    }

    latest.map(|latest_modified_secs| CursorStoreFreshness {
        latest_modified_secs,
        total_bytes,
    })
}

/// Reads Cursor's cached access token from `state.vscdb` (`ItemTable` key
/// `cursorAuth/accessToken`), ignoring empty or `cursor-safe-storage:` values.
pub fn read_cursor_auth_token(vscdb_path: Option<&Path>) -> Option<String> {
    let resolved = match vscdb_path {
        Some(p) if !p.as_os_str().is_empty() => p.to_path_buf(),
        _ => {
            let home = std::env::var("HOME").ok()?;
            PathBuf::from(home)
                .join("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        }
    };
    if !resolved.is_file() {
        return None;
    }
    let conn = open_readonly(&resolved)?;
    let raw: String = conn
        .query_row(
            "SELECT value FROM ItemTable WHERE key = 'cursorAuth/accessToken' LIMIT 1",
            [],
            |row| row.get(0),
        )
        .ok()?;
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.starts_with("cursor-safe-storage:") {
        return None;
    }
    Some(trimmed.to_string())
}

/// Parses Cursor's root protobuf field 5 (context usage summary):
/// - field 1 (varint): current context occupancy in tokens
/// - field 2 (varint): active model context window limit in tokens
pub fn parse_root_blob_context_usage(bytes: &[u8]) -> Option<(u64, u64)> {
    let mut offset = 0usize;

    fn read_varint(buf: &[u8], cursor: &mut usize) -> Option<u64> {
        let mut value = 0u64;
        let mut shift = 0u32;
        while *cursor < buf.len() && shift < 64 {
            let byte = buf[*cursor];
            *cursor += 1;
            value |= u64::from(byte & 0x7F) << shift;
            if (byte & 0x80) == 0 {
                return Some(value);
            }
            shift += 7;
        }
        None
    }

    fn parse_summary(sub: &[u8]) -> Option<(u64, u64)> {
        let mut sub_offset = 0usize;
        let mut used = 0u64;
        let mut limit = 0u64;
        while sub_offset < sub.len() {
            let tag = read_varint(sub, &mut sub_offset)?;
            let field_number = tag >> 3;
            let wire_type = tag & 0x07;
            if field_number == 0 {
                return None;
            }
            match wire_type {
                0 => {
                    let val = read_varint(sub, &mut sub_offset)?;
                    if field_number == 1 {
                        used = val;
                    } else if field_number == 2 {
                        limit = val;
                    }
                }
                1 => {
                    if sub_offset + 8 > sub.len() {
                        return None;
                    }
                    sub_offset += 8;
                }
                2 => {
                    let len = read_varint(sub, &mut sub_offset)? as usize;
                    if len > sub.len().saturating_sub(sub_offset) {
                        return None;
                    }
                    sub_offset += len;
                }
                5 => {
                    if sub_offset + 4 > sub.len() {
                        return None;
                    }
                    sub_offset += 4;
                }
                _ => return None,
            }
        }
        let valid_limit = if (1_000..=20_000_000).contains(&limit) {
            limit
        } else {
            0
        };
        if used > 0 || valid_limit > 0 {
            Some((used, valid_limit))
        } else {
            None
        }
    }

    while offset < bytes.len() {
        let Some(tag) = read_varint(bytes, &mut offset) else {
            break;
        };
        let field_number = tag >> 3;
        let wire_type = tag & 0x07;
        match wire_type {
            0 => {
                read_varint(bytes, &mut offset)?;
            }
            1 => {
                if offset + 8 > bytes.len() {
                    return None;
                }
                offset += 8;
            }
            2 => {
                let len = read_varint(bytes, &mut offset)? as usize;
                if len > bytes.len().saturating_sub(offset) {
                    return None;
                }
                if field_number == 5 && len > 0 {
                    if let Some(parsed) = parse_summary(&bytes[offset..offset + len]) {
                        return Some(parsed);
                    }
                }
                offset += len;
            }
            5 => {
                if offset + 4 > bytes.len() {
                    return None;
                }
                offset += 4;
            }
            _ => return None,
        }
    }
    None
}

/// Parses repeated field 1 (32-byte SHA-256 blob hashes) from Cursor's protobuf root blob.
pub fn parse_root_blob_child_ids(bytes: &[u8]) -> Vec<String> {
    let mut ids = Vec::new();
    let mut offset = 0usize;

    fn read_varint(buf: &[u8], cursor: &mut usize) -> Option<u64> {
        let mut value = 0u64;
        let mut shift = 0u32;
        while *cursor < buf.len() && shift < 64 {
            let byte = buf[*cursor];
            *cursor += 1;
            value |= u64::from(byte & 0x7F) << shift;
            if (byte & 0x80) == 0 {
                return Some(value);
            }
            shift += 7;
        }
        None
    }

    while offset < bytes.len() {
        let Some(tag) = read_varint(bytes, &mut offset) else {
            break;
        };
        let field_number = tag >> 3;
        let wire_type = tag & 0x07;
        match wire_type {
            0 => {
                if read_varint(bytes, &mut offset).is_none() {
                    return ids;
                }
            }
            1 => {
                if offset + 8 > bytes.len() {
                    return ids;
                }
                offset += 8;
            }
            2 => {
                let Some(len) = read_varint(bytes, &mut offset) else {
                    return ids;
                };
                let len = len as usize;
                if len > bytes.len().saturating_sub(offset) {
                    return ids;
                }
                if field_number == 1 && len == 32 {
                    ids.push(bytes_to_hex(&bytes[offset..offset + len]));
                }
                offset += len;
            }
            5 => {
                if offset + 4 > bytes.len() {
                    return ids;
                }
                offset += 4;
            }
            _ => return ids,
        }
    }
    ids
}

fn open_readonly(db_path: &Path) -> Option<Connection> {
    let conn = Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()?;
    let _ = conn.execute_batch("PRAGMA query_only = ON;");
    Some(conn)
}

fn read_root_metadata(conn: &Connection) -> Option<(String, Option<String>)> {
    let raw_meta: String = conn
        .query_row("SELECT value FROM meta WHERE key = '0' LIMIT 1", [], |r| {
            r.get(0)
        })
        .ok()?;
    if raw_meta.is_empty() {
        return None;
    }
    let json_bytes = if raw_meta.starts_with('{') {
        raw_meta.into_bytes()
    } else {
        decode_hex(&raw_meta)?
    };
    let json: serde_json::Value = serde_json::from_slice(&json_bytes).ok()?;
    let root_id = json
        .get("latestRootBlobId")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())?
        .to_string();
    let model = json
        .get("lastUsedModel")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);
    Some((root_id, model))
}

fn read_blob(conn: &Connection, id: &str) -> Option<Vec<u8>> {
    conn.query_row(
        "SELECT data FROM blobs WHERE id = ?1 LIMIT 1",
        [id],
        |r| r.get(0),
    )
    .ok()
}

pub fn load_context_usage_from_db(db_path: &Path) -> Option<CursorContextUsage> {
    let conn = open_readonly(db_path)?;
    let (root_id, last_used_model) = read_root_metadata(&conn)?;
    let root_data = read_blob(&conn, &root_id)?;
    let (used_tokens, window_limit) = parse_root_blob_context_usage(&root_data)?;
    Some(CursorContextUsage {
        used_tokens,
        window_limit,
        last_used_model,
    })
}

pub fn load_messages_for_transcript(transcript_path: &str) -> Option<Vec<CursorStoreMessage>> {
    let db_path = store_db_path(transcript_path, None)?;
    load_messages_from_db(&db_path)
}

pub fn load_messages_from_db(db_path: &Path) -> Option<Vec<CursorStoreMessage>> {
    let conn = open_readonly(db_path)?;
    let (root_id, _) = read_root_metadata(&conn)?;
    let root_data = read_blob(&conn, &root_id)?;
    let child_ids = parse_root_blob_child_ids(&root_data);
    if child_ids.is_empty() {
        return None;
    }

    let mut stmt = conn
        .prepare("SELECT data FROM blobs WHERE id = ?1 LIMIT 1")
        .ok()?;
    let mut messages = Vec::with_capacity(child_ids.len());
    for child_id in child_ids {
        let Ok(blob_data) = stmt.query_row([&child_id], |r| r.get::<_, Vec<u8>>(0)) else {
            continue;
        };
        let Ok(json) = serde_json::from_slice::<serde_json::Value>(&blob_data) else {
            continue;
        };
        let Some(role) = json.get("role").and_then(|v| v.as_str()) else {
            continue;
        };
        let Some(content) = json.get("content") else {
            continue;
        };
        let id = json.get("id").and_then(|v| {
            v.as_str()
                .filter(|s| !s.is_empty())
                .map(ToString::to_string)
                .or_else(|| v.as_i64().map(|n| n.to_string()))
                .or_else(|| v.as_u64().map(|n| n.to_string()))
        });
        messages.push(CursorStoreMessage {
            role: role.to_string(),
            id,
            content: content.clone(),
        });
    }
    if messages.is_empty() {
        None
    } else {
        Some(messages)
    }
}

/// Returns true if a Cursor `store.db` `role == "user"` message represents a real user turn
/// (excluding synthetic `<user_info>` and `<system_reminder>` harness blocks).
pub fn is_real_cursor_user_prompt(content: &serde_json::Value) -> bool {
    let raw_prompt = if let Some(s) = content.as_str() {
        s.to_string()
    } else if let Some(arr) = content.as_array() {
        let parts: Vec<&str> = arr
            .iter()
            .filter_map(|b| {
                if b.get("type").and_then(|v| v.as_str()) == Some("text") {
                    b.get("text")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                } else {
                    None
                }
            })
            .collect();
        if parts.is_empty() {
            return false;
        }
        parts.join("\n")
    } else {
        return false;
    };

    if !raw_prompt.contains("<user_query>") {
        let trimmed = raw_prompt.trim_start();
        if trimmed.starts_with("<user_info>") || trimmed.starts_with("<system_reminder>") {
            return false;
        }
    }

    let cleaned = strip_prompt_wrappers(&raw_prompt);
    !cleaned.is_empty() || raw_prompt.contains("<image_files>") || raw_prompt.contains("<attached_files>")
}

fn decode_hex(hex: &str) -> Option<Vec<u8>> {
    let bytes = hex.as_bytes();
    if bytes.is_empty() || !bytes.len().is_multiple_of(2) {
        return None;
    }
    let mut out = Vec::with_capacity(bytes.len() / 2);
    let mut i = 0;
    while i < bytes.len() {
        let hi = hex_nibble(bytes[i])?;
        let lo = hex_nibble(bytes[i + 1])?;
        out.push((hi << 4) | lo);
        i += 2;
    }
    Some(out)
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'A'..=b'F' => Some(b - b'A' + 10),
        b'a'..=b'f' => Some(b - b'a' + 10),
        _ => None,
    }
}

fn bytes_to_hex(bytes: &[u8]) -> String {
    const LUT: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(LUT[(b >> 4) as usize] as char);
        out.push(LUT[(b & 0x0F) as usize] as char);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_cursor_auth_token_and_rejects_safe_storage_placeholder() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-cursor-auth-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let db_path = tmp.join("state.vscdb");

        {
            let conn = Connection::open(&db_path).unwrap();
            conn.execute_batch(
                "CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value TEXT);
                 INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', 'eyJhbGciOiJIUzI1NiJ9.test.sig');",
            )
            .unwrap();
        }
        assert_eq!(
            read_cursor_auth_token(Some(&db_path)).as_deref(),
            Some("eyJhbGciOiJIUzI1NiJ9.test.sig")
        );
        let freshness = store_freshness(&db_path).expect("freshness should be populated");
        assert!(freshness.total_bytes > 0);
        assert!(freshness.latest_modified_secs > 0.0);

        {
            let conn = Connection::open(&db_path).unwrap();
            conn.execute(
                "UPDATE ItemTable SET value = 'cursor-safe-storage:abc' WHERE key = 'cursorAuth/accessToken'",
                [],
            )
            .unwrap();
        }
        assert!(read_cursor_auth_token(Some(&db_path)).is_none());

        let _ = fs::remove_dir_all(&tmp);
    }
}
