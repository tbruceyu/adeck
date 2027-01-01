//! Local host filesystem handlers for headless `adeck-daemon` file & directory
//! RPCs (`directories.list`, `files.list`, `files.stat`, `files.chunk`).
//!
//! When a desktop GUI provider is mounted, `RemoteHost` forwards file commands
//! to that provider so desktop preferences and remote-SSH providers stay in
//! control. When `adeck-daemon` runs headless (`mounted_provider_count == 0`),
//! these handlers serve the local host filesystem directly using the exact
//! contract expected by iOS and Web clients.

use std::cmp::Ordering;
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Component, Path, PathBuf};
use std::time::UNIX_EPOCH;

use base64::Engine as _;
use serde_json::{Value, json};

const MAX_FILE_BYTES: u64 = 1024 * 1024 * 1024;
const COMPRESSION_THRESHOLD_BYTES: u64 = 100 * 1024 * 1024;
const MAX_CHUNK_BYTES: usize = 256 * 1024;
const MAX_LIST_ENTRIES: usize = 500;
const MAX_PATH_BYTES: usize = 4_096;
const MAX_NAME_BYTES: usize = 255;

/// Dispatches a local headless file/directory command packet and returns the
/// canonical `{ "ok": true, "<key>": ... }` or `{ "ok": false, "error": "..." }`
/// reply JSON.
pub fn handle_local_file_command(kind: &str, params: &Value) -> Value {
    match kind {
        "directory_command" | "directories.list" => browse_directories(params),
        "file_list_command" | "files.list" => list_files(params),
        "file_stat_command" | "files.stat" => stat_file(params),
        "file_chunk_command" | "files.chunk" => read_file_chunk(params),
        _ => json!({ "ok": false, "error": "unknown_method" }),
    }
}

pub fn browse_directories(params: &Value) -> Value {
    let raw_path = match extract_optional_path(params) {
        Ok(Some(p)) => p,
        Ok(None) => default_home_dir(),
        Err(()) => return err_reply("invalid_directory_path"),
    };
    if !is_valid_path(&raw_path) {
        return err_reply("invalid_directory_path");
    }
    let include_hidden = params
        .get("include_hidden")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    let dir = normalize_lexical_path(Path::new(&raw_path));
    let meta = match fs::metadata(&dir) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return err_reply("directory_not_found");
        }
        Err(_) => return err_reply("directory_unreadable"),
    };
    if !meta.is_dir() {
        return err_reply("invalid_directory_path");
    }

    let read_dir = match fs::read_dir(&dir) {
        Ok(rd) => rd,
        Err(_) => return err_reply("directory_unreadable"),
    };

    let mut entries: Vec<(String, String, bool)> = Vec::new();
    for item in read_dir.flatten() {
        let name = item.file_name().to_string_lossy().into_owned();
        let hidden = name.starts_with('.');
        if !include_hidden && hidden {
            continue;
        }
        if !is_valid_name(&name) {
            continue;
        }
        let child_path = normalize_lexical_path(&item.path());
        let child_str = child_path.to_string_lossy().into_owned();
        if child_str.len() > MAX_PATH_BYTES {
            continue;
        }
        let Ok(child_meta) = fs::metadata(&child_path) else {
            continue;
        };
        if !child_meta.is_dir() {
            continue;
        }
        entries.push((name, child_str, hidden));
    }

    entries.sort_by(|a, b| compare_names(&a.0, &b.0));
    entries.truncate(MAX_LIST_ENTRIES);

    let dir_str = dir.to_string_lossy().into_owned();
    let parent_path = parent_path_json(&dir);
    let json_entries: Vec<Value> = entries
        .into_iter()
        .map(|(name, path, hidden)| {
            json!({
                "name": name,
                "path": path,
                "hidden": hidden,
            })
        })
        .collect();

    json!({
        "ok": true,
        "listing": {
            "path": dir_str,
            "parent_path": parent_path,
            "entries": json_entries,
        }
    })
}

pub fn list_files(params: &Value) -> Value {
    let raw_path = match extract_optional_path(params) {
        Ok(Some(p)) => p,
        Ok(None) => default_home_dir(),
        Err(()) => return err_reply("invalid_file_path"),
    };
    if !is_valid_path(&raw_path) {
        return err_reply("invalid_file_path");
    }
    let include_hidden = params
        .get("include_hidden")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let offset = params
        .get("offset")
        .and_then(Value::as_u64)
        .map(|v| v as usize)
        .unwrap_or(0);
    let limit = params
        .get("limit")
        .and_then(Value::as_u64)
        .map(|v| (v as usize).clamp(1, MAX_LIST_ENTRIES))
        .unwrap_or(200);

    let dir = normalize_lexical_path(Path::new(&raw_path));
    let meta = match fs::metadata(&dir) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return err_reply("file_not_found"),
        Err(_) => return err_reply("file_unreadable"),
    };
    if !meta.is_dir() {
        return err_reply("invalid_file_path");
    }

    let read_dir = match fs::read_dir(&dir) {
        Ok(rd) => rd,
        Err(_) => return err_reply("file_unreadable"),
    };

    struct Entry {
        name: String,
        path: String,
        is_dir: bool,
        hidden: bool,
        size: u64,
        mtime: f64,
        mime_type: Option<&'static str>,
        transferable: bool,
    }

    let mut entries: Vec<Entry> = Vec::new();
    for item in read_dir.flatten() {
        let name = item.file_name().to_string_lossy().into_owned();
        let hidden = name.starts_with('.');
        if !include_hidden && hidden {
            continue;
        }
        if !is_valid_name(&name) {
            continue;
        }
        let child_path = normalize_lexical_path(&item.path());
        let child_str = child_path.to_string_lossy().into_owned();
        if child_str.len() > MAX_PATH_BYTES {
            continue;
        }
        let Ok(child_meta) = fs::metadata(&child_path) else {
            continue;
        };
        let is_dir = child_meta.is_dir();
        if !is_dir && !child_meta.is_file() {
            continue;
        }
        let size = if is_dir { 0 } else { child_meta.len() };
        let mtime = metadata_mtime(&child_meta);
        entries.push(Entry {
            name,
            mime_type: mime_type_for_path(&child_path, is_dir),
            path: child_str,
            is_dir,
            hidden,
            size,
            mtime,
            transferable: !is_dir && size <= MAX_FILE_BYTES,
        });
    }

    entries.sort_by(|a, b| match (a.is_dir, b.is_dir) {
        (true, false) => Ordering::Less,
        (false, true) => Ordering::Greater,
        _ => compare_names(&a.name, &b.name),
    });

    let total_count = entries.len();
    let clamped_offset = offset.min(total_count);
    let end = (clamped_offset + limit).min(total_count);
    let has_more = end < total_count;
    let page: Vec<Value> = entries[clamped_offset..end]
        .iter()
        .map(|entry| {
            json!({
                "name": entry.name,
                "path": entry.path,
                "is_dir": entry.is_dir,
                "hidden": entry.hidden,
                "size": entry.size,
                "mtime": entry.mtime,
                "mime_type": entry.mime_type,
                "transferable": entry.transferable,
            })
        })
        .collect();

    json!({
        "ok": true,
        "listing": {
            "path": dir.to_string_lossy(),
            "parent_path": parent_path_json(&dir),
            "total_count": total_count,
            "has_more": has_more,
            "entries": page,
        }
    })
}

pub fn stat_file(params: &Value) -> Value {
    let Some(raw_path) = params.get("path").and_then(Value::as_str) else {
        return err_reply("invalid_file_path");
    };
    if !is_valid_path(raw_path) {
        return err_reply("invalid_file_path");
    }
    let path = normalize_lexical_path(Path::new(raw_path));
    let meta = match fs::metadata(&path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return err_reply("file_not_found"),
        Err(_) => return err_reply("file_unreadable"),
    };
    let is_dir = meta.is_dir();
    let size = if is_dir { 0 } else { meta.len() };
    let mtime = metadata_mtime(&meta);
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "/".to_string());

    json!({
        "ok": true,
        "stat": {
            "name": name,
            "path": path.to_string_lossy(),
            "is_dir": is_dir,
            "size": size,
            "mtime": mtime,
            "mime_type": mime_type_for_path(&path, is_dir),
            "transferable": !is_dir && size <= MAX_FILE_BYTES,
            "compressible": !is_dir && is_compressible(&path, size),
        }
    })
}

pub struct BinaryFileChunk {
    pub meta: Value,
    pub payload: Vec<u8>,
}

impl BinaryFileChunk {
    /// Encodes a compact binary chunk frame compatible with iOS/Web `RemoteFileService`:
    /// `[4-byte big-endian meta JSON length][UTF-8 meta JSON][payload bytes]`.
    pub fn encode_frame(&self) -> Result<Vec<u8>, String> {
        let meta_bytes = serde_json::to_vec(&self.meta).map_err(|_| "internal_error".to_string())?;
        let meta_len = u32::try_from(meta_bytes.len()).map_err(|_| "internal_error".to_string())?;
        let mut frame = Vec::with_capacity(4 + meta_bytes.len() + self.payload.len());
        frame.extend_from_slice(&meta_len.to_be_bytes());
        frame.extend_from_slice(&meta_bytes);
        frame.extend_from_slice(&self.payload);
        Ok(frame)
    }
}

/// Reads a single file chunk as raw bytes + metadata for binary P2P / Splice
/// `file_attach` streaming (zero Base64 overhead).
pub fn read_file_chunk_binary(params: &Value, req_id: i64) -> Result<BinaryFileChunk, String> {
    let raw_path = params
        .get("path")
        .and_then(Value::as_str)
        .ok_or_else(|| "invalid_file_path".to_string())?;
    if !is_valid_path(raw_path) {
        return Err("invalid_file_path".to_string());
    }
    let offset = params.get("offset").and_then(Value::as_u64).unwrap_or(0);
    let length_u64 = params
        .get("length")
        .and_then(Value::as_u64)
        .ok_or_else(|| "invalid_file_range".to_string())?;
    let length = length_u64 as usize;
    if length == 0 || length > MAX_CHUNK_BYTES {
        return Err("invalid_file_range".to_string());
    }

    let path = normalize_lexical_path(Path::new(raw_path));
    let meta = fs::metadata(&path).map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            "file_not_found".to_string()
        } else {
            "file_unreadable".to_string()
        }
    })?;
    if meta.is_dir() {
        return Err("is_directory".to_string());
    }
    let file_size = meta.len();
    if file_size > MAX_FILE_BYTES {
        return Err("file_too_large".to_string());
    }
    if offset > file_size {
        return Err("invalid_file_range".to_string());
    }
    let mtime = metadata_mtime(&meta);
    let remaining = file_size - offset;
    let to_read = (length as u64).min(remaining) as usize;

    let mut buf = vec![0u8; to_read];
    let bytes_read = if to_read == 0 {
        0
    } else {
        let mut file = File::open(&path).map_err(|_| "file_unreadable".to_string())?;
        file.seek(SeekFrom::Start(offset))
            .map_err(|_| "file_unreadable".to_string())?;
        read_up_to(&mut file, &mut buf).map_err(|_| "file_unreadable".to_string())?
    };
    buf.truncate(bytes_read);

    let eof = offset + (bytes_read as u64) >= file_size;
    let chunk_meta = json!({
        "type": "chunk_data",
        "req_id": req_id,
        "path": path.to_string_lossy(),
        "offset": offset,
        "raw_length": bytes_read,
        "encoding": "raw",
        "eof": eof,
        "size": file_size,
        "mtime": mtime,
    });
    Ok(BinaryFileChunk {
        meta: chunk_meta,
        payload: buf,
    })
}

pub fn read_file_chunk(params: &Value) -> Value {
    let Some(raw_path) = params.get("path").and_then(Value::as_str) else {
        return err_reply("invalid_file_path");
    };
    if !is_valid_path(raw_path) {
        return err_reply("invalid_file_path");
    }
    let offset = params.get("offset").and_then(Value::as_u64).unwrap_or(0);
    let Some(length_u64) = params.get("length").and_then(Value::as_u64) else {
        return err_reply("invalid_file_range");
    };
    let length = length_u64 as usize;
    if length == 0 || length > MAX_CHUNK_BYTES {
        return err_reply("invalid_file_range");
    }

    let path = normalize_lexical_path(Path::new(raw_path));
    let meta = match fs::metadata(&path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return err_reply("file_not_found"),
        Err(_) => return err_reply("file_unreadable"),
    };
    if meta.is_dir() {
        return err_reply("is_directory");
    }
    let file_size = meta.len();
    if file_size > MAX_FILE_BYTES {
        return err_reply("file_too_large");
    }
    if offset > file_size {
        return err_reply("invalid_file_range");
    }
    let mtime = metadata_mtime(&meta);
    let remaining = file_size - offset;
    let to_read = (length as u64).min(remaining) as usize;

    let mut buf = vec![0u8; to_read];
    let bytes_read = if to_read == 0 {
        0
    } else {
        let mut file = match File::open(&path) {
            Ok(f) => f,
            Err(_) => return err_reply("file_unreadable"),
        };
        if file.seek(SeekFrom::Start(offset)).is_err() {
            return err_reply("file_unreadable");
        }
        match read_up_to(&mut file, &mut buf) {
            Ok(n) => n,
            Err(_) => return err_reply("file_unreadable"),
        }
    };
    buf.truncate(bytes_read);

    let eof = offset + (bytes_read as u64) >= file_size;
    let encoded = base64::engine::general_purpose::STANDARD.encode(&buf);

    json!({
        "ok": true,
        "chunk": {
            "path": path.to_string_lossy(),
            "offset": offset,
            "raw_length": bytes_read,
            "encoding": "raw",
            "data": encoded,
            "eof": eof,
            "size": file_size,
            "mtime": mtime,
        }
    })
}

fn read_up_to(file: &mut File, buf: &mut [u8]) -> std::io::Result<usize> {
    let mut total = 0;
    while total < buf.len() {
        let n = file.read(&mut buf[total..])?;
        if n == 0 {
            break;
        }
        total += n;
    }
    Ok(total)
}

fn err_reply(code: &str) -> Value {
    json!({ "ok": false, "error": code })
}

fn extract_optional_path(params: &Value) -> Result<Option<String>, ()> {
    match params.get("path") {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.clone())),
        _ => Err(()),
    }
}

fn default_home_dir() -> String {
    std::env::var("HOME")
        .ok()
        .filter(|p| !p.is_empty() && p.starts_with('/'))
        .unwrap_or_else(|| "/".to_string())
}

fn is_valid_path(value: &str) -> bool {
    !value.is_empty()
        && value.starts_with('/')
        && !value.contains('\0')
        && value.len() <= MAX_PATH_BYTES
}

fn is_valid_name(name: &str) -> bool {
    !name.is_empty() && !name.contains('/') && !name.contains('\0') && name.len() <= MAX_NAME_BYTES
}

fn normalize_lexical_path(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for component in path.components() {
        match component {
            Component::Prefix(p) => out.push(p.as_os_str()),
            Component::RootDir => out.push(Component::RootDir.as_os_str()),
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            Component::Normal(part) => out.push(part),
        }
    }
    if out.as_os_str().is_empty() {
        PathBuf::from("/")
    } else {
        out
    }
}

fn parent_path_json(path: &Path) -> Value {
    if path == Path::new("/") {
        Value::Null
    } else {
        path.parent()
            .map(|p| Value::String(p.to_string_lossy().into_owned()))
            .unwrap_or(Value::Null)
    }
}

fn metadata_mtime(meta: &fs::Metadata) -> f64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn compare_names(lhs: &str, rhs: &str) -> Ordering {
    lhs.to_lowercase()
        .cmp(&rhs.to_lowercase())
        .then_with(|| lhs.cmp(rhs))
}

fn is_compressible(path: &Path, size: u64) -> bool {
    if size < COMPRESSION_THRESHOLD_BYTES {
        return false;
    }
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.to_ascii_lowercase())
        .unwrap_or_default();
    !matches!(
        ext.as_str(),
        "mp4"
            | "mov"
            | "m4v"
            | "mkv"
            | "avi"
            | "webm"
            | "ts"
            | "m2ts"
            | "flv"
            | "wmv"
            | "3gp"
            | "mp3"
            | "m4a"
            | "aac"
            | "ogg"
            | "opus"
            | "flac"
            | "wma"
            | "jpg"
            | "jpeg"
            | "png"
            | "webp"
            | "heic"
            | "heif"
            | "gif"
            | "avif"
            | "jp2"
            | "zip"
            | "gz"
            | "gzip"
            | "tgz"
            | "bz2"
            | "xz"
            | "7z"
            | "rar"
            | "zst"
            | "lz4"
            | "dmg"
            | "pkg"
            | "ipa"
            | "apk"
            | "jar"
            | "war"
            | "pdf"
            | "woff"
            | "woff2"
            | "br"
    )
}

fn mime_type_for_path(path: &Path, is_dir: bool) -> Option<&'static str> {
    if is_dir {
        return None;
    }
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.to_ascii_lowercase())?;
    match ext.as_str() {
        "mp4" | "m4v" => Some("video/mp4"),
        "mov" => Some("video/quicktime"),
        "mkv" => Some("video/x-matroska"),
        "webm" => Some("video/webm"),
        "mp3" => Some("audio/mpeg"),
        "m4a" => Some("audio/mp4"),
        "wav" => Some("audio/wav"),
        "aac" => Some("audio/aac"),
        "flac" => Some("audio/flac"),
        "ogg" => Some("audio/ogg"),
        "png" => Some("image/png"),
        "jpg" | "jpeg" => Some("image/jpeg"),
        "gif" => Some("image/gif"),
        "webp" => Some("image/webp"),
        "heic" => Some("image/heic"),
        "heif" => Some("image/heif"),
        "svg" => Some("image/svg+xml"),
        "pdf" => Some("application/pdf"),
        "zip" => Some("application/zip"),
        "gz" | "gzip" | "tgz" => Some("application/gzip"),
        "md" | "markdown" => Some("text/markdown"),
        "json" | "jsonl" => Some("application/json"),
        "yaml" | "yml" => Some("text/yaml"),
        "xml" => Some("application/xml"),
        "html" | "htm" => Some("text/html"),
        "css" => Some("text/css"),
        "txt" | "swift" | "py" | "ts" | "tsx" | "js" | "jsx" | "rs" | "go" | "zig" | "c" | "h"
        | "cc" | "cpp" | "hpp" | "sh" | "zsh" | "bash" | "toml" | "log" | "sql" | "csv" => {
            Some("text/plain")
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use uuid::Uuid;

    fn make_temp_dir() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("adeck-remote-files-{}", Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn browse_directories_lists_and_filters_hidden() {
        let root = make_temp_dir();
        fs::create_dir(root.join("alpha")).unwrap();
        fs::create_dir(root.join("Beta")).unwrap();
        fs::create_dir(root.join(".hidden_dir")).unwrap();
        fs::write(root.join("note.txt"), b"hello").unwrap();

        let res = browse_directories(&json!({
            "path": root.to_string_lossy(),
            "include_hidden": false,
        }));
        assert_eq!(res["ok"], true);
        let names: Vec<&str> = res["listing"]["entries"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|e| e["name"].as_str())
            .collect();
        assert_eq!(names, vec!["alpha", "Beta"]);

        let res_hidden = browse_directories(&json!({
            "path": root.to_string_lossy(),
            "include_hidden": true,
        }));
        let names_hidden: Vec<&str> = res_hidden["listing"]["entries"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|e| e["name"].as_str())
            .collect();
        assert_eq!(names_hidden, vec![".hidden_dir", "alpha", "Beta"]);

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn list_files_sorts_dirs_first_and_paginates() {
        let root = make_temp_dir();
        fs::create_dir(root.join("folder")).unwrap();
        fs::write(root.join("b.rs"), b"fn main() {}").unwrap();
        fs::write(root.join("a.png"), b"\x89PNG").unwrap();

        let page1 = list_files(&json!({
            "path": root.to_string_lossy(),
            "include_hidden": false,
            "offset": 0,
            "limit": 2,
        }));
        assert_eq!(page1["ok"], true);
        assert_eq!(page1["listing"]["total_count"], 3);
        assert_eq!(page1["listing"]["has_more"], true);
        let entries = page1["listing"]["entries"].as_array().unwrap();
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0]["name"], "folder");
        assert_eq!(entries[0]["is_dir"], true);
        assert_eq!(entries[1]["name"], "a.png");
        assert_eq!(entries[1]["mime_type"], "image/png");
        assert_eq!(entries[1]["transferable"], true);

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn stat_and_read_chunk_round_trip() {
        let root = make_temp_dir();
        let file_path = root.join("hello.txt");
        fs::write(&file_path, b"abcdef0123456789").unwrap();

        let stat = stat_file(&json!({ "path": file_path.to_string_lossy() }));
        assert_eq!(stat["ok"], true);
        assert_eq!(stat["stat"]["name"], "hello.txt");
        assert_eq!(stat["stat"]["is_dir"], false);
        assert_eq!(stat["stat"]["size"], 16);
        assert_eq!(stat["stat"]["mime_type"], "text/plain");
        assert_eq!(stat["stat"]["transferable"], true);

        let chunk = read_file_chunk(&json!({
            "path": file_path.to_string_lossy(),
            "offset": 6,
            "length": 10,
        }));
        assert_eq!(chunk["ok"], true);
        assert_eq!(chunk["chunk"]["raw_length"], 10);
        assert_eq!(chunk["chunk"]["eof"], true);
        let decoded = base64::engine::general_purpose::STANDARD
            .decode(chunk["chunk"]["data"].as_str().unwrap())
            .unwrap();
        assert_eq!(decoded, b"0123456789");

        let invalid = stat_file(&json!({ "path": "relative/path.txt" }));
        assert_eq!(invalid["ok"], false);
        assert_eq!(invalid["error"], "invalid_file_path");

        let bin = read_file_chunk_binary(
            &json!({
                "path": file_path.to_string_lossy(),
                "offset": 0,
                "length": 6,
            }),
            42,
        )
        .unwrap();
        let frame = bin.encode_frame().unwrap();
        let meta_len = u32::from_be_bytes([frame[0], frame[1], frame[2], frame[3]]) as usize;
        let meta: Value = serde_json::from_slice(&frame[4..4 + meta_len]).unwrap();
        assert_eq!(meta["type"], "chunk_data");
        assert_eq!(meta["req_id"], 42);
        assert_eq!(meta["raw_length"], 6);
        assert_eq!(meta["eof"], false);
        assert_eq!(&frame[4 + meta_len..], b"abcdef");

        let _ = fs::remove_dir_all(&root);
    }
}
