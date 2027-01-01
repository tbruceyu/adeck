//! Local host filesystem handlers for headless `adeck-daemon` file & directory
//! RPCs (`directories.list`, `files.list`, `files.stat`, `files.chunk`).
//!
//! When a desktop GUI provider is mounted, `RemoteHost` forwards file commands
//! to that provider so desktop preferences and remote-SSH providers stay in
//! control. When `adeck-daemon` runs headless (`mounted_provider_count == 0`),
//! these handlers serve the local host filesystem directly using the exact
//! contract expected by iOS and Web clients.

use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine as _;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use uuid::Uuid;

const MAX_FILE_BYTES: u64 = 1024 * 1024 * 1024;
const COMPRESSION_THRESHOLD_BYTES: u64 = 100 * 1024 * 1024;
const MAX_CHUNK_BYTES: usize = 256 * 1024;
const MAX_LIST_ENTRIES: usize = 500;
const MAX_PATH_BYTES: usize = 4_096;
const MAX_NAME_BYTES: usize = 255;

/// Maximum size for a single remote attachment uploaded from mobile/web (50 MiB).
pub const MAX_UPLOAD_FILE_BYTES: u64 = 50 * 1024 * 1024;
/// Maximum payload bytes accepted in a single binary `upload_chunk` frame (512 KiB).
pub const MAX_UPLOAD_CHUNK_BYTES: usize = 512 * 1024;
/// Maximum simultaneous in-flight uploads on a single `file_attach` session.
pub const MAX_CONCURRENT_UPLOADS_PER_SESSION: usize = 4;
/// Orphan `.part` files older than 1 hour are purged during attachment directory pruning.
const ORPHAN_PART_MAX_AGE: Duration = Duration::from_secs(3_600);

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

/// Canonical storage root for remote attachments materialized by `adeck-daemon`.
pub fn remote_attachments_root_dir(data_dir: &Path) -> PathBuf {
    if let Some(parent) = data_dir.parent()
        && parent.file_name().and_then(|n| n.to_str()) == Some(".adeck")
    {
        return parent.join("attachments").join("remote");
    }
    data_dir.join("attachments").join("remote")
}

/// Optional debug sibling root used by macOS Debug builds (`~/.adeck/attachments-debug/remote`).
pub fn remote_attachments_debug_root_dir(data_dir: &Path) -> Option<PathBuf> {
    if let Some(parent) = data_dir.parent()
        && parent.file_name().and_then(|n| n.to_str()) == Some(".adeck")
    {
        return Some(parent.join("attachments-debug").join("remote"));
    }
    None
}

pub fn set_private_permissions(path: &Path, mode: u32) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(mode));
    }
    #[cfg(not(unix))]
    {
        let _ = (path, mode);
    }
}

/// Returns the prompt line prefix for an attached local path (`Attached image:`,
/// `Attached video:`, or `Attached file:`).
pub fn format_attachment_line(path: &str, media_type: Option<&str>) -> String {
    let lower_mime = media_type
        .map(|m| m.trim().to_ascii_lowercase())
        .unwrap_or_default();
    let ext = Path::new(path)
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.to_ascii_lowercase())
        .unwrap_or_default();

    let is_video = lower_mime.starts_with("video/")
        || matches!(
            ext.as_str(),
            "mp4" | "mov" | "m4v" | "mkv" | "avi" | "webm" | "3gp"
        );
    let is_image = !is_video
        && (lower_mime.starts_with("image/")
            || matches!(
                ext.as_str(),
                "jpg"
                    | "jpeg"
                    | "png"
                    | "gif"
                    | "webp"
                    | "heic"
                    | "heif"
                    | "bmp"
                    | "tif"
                    | "tiff"
                    | "avif"
            ));

    if is_video {
        format!("Attached video: {path}")
    } else if is_image {
        format!("Attached image: {path}")
    } else {
        format!("Attached file: {path}")
    }
}

/// Strictly validates that `raw_path` points to an existing regular non-symlink
/// file inside the host's remote attachments root (or its macOS Debug sibling)
/// and obeys `MAX_UPLOAD_FILE_BYTES`.
pub fn validate_uploaded_attachment_path(
    data_dir: &Path,
    raw_path: &str,
) -> Result<PathBuf, &'static str> {
    let trimmed = raw_path.trim();
    if trimmed.is_empty() || trimmed.len() > MAX_PATH_BYTES || trimmed.contains('\0') {
        return Err("invalid_attachment");
    }
    let candidate = Path::new(trimmed);
    if !candidate.is_absolute() {
        return Err("invalid_attachment");
    }
    let sym_meta = fs::symlink_metadata(candidate).map_err(|_| "invalid_attachment")?;
    if !sym_meta.is_file() || sym_meta.file_type().is_symlink() {
        return Err("invalid_attachment");
    }
    if sym_meta.len() == 0 || sym_meta.len() > MAX_UPLOAD_FILE_BYTES {
        return Err("file_too_large");
    }

    let canonical = fs::canonicalize(candidate).map_err(|_| "invalid_attachment")?;
    let mut allowed_roots = vec![remote_attachments_root_dir(data_dir)];
    if let Some(debug_root) = remote_attachments_debug_root_dir(data_dir) {
        allowed_roots.push(debug_root);
    }
    let in_allowed_root = allowed_roots.iter().any(|root| {
        fs::canonicalize(root)
            .map(|canon_root| canonical.starts_with(&canon_root))
            .unwrap_or(false)
    });
    if !in_allowed_root {
        return Err("invalid_attachment");
    }
    Ok(canonical)
}

/// Prunes all stored attachment files (images, videos, documents) under
/// `root_dir/<YYYY-MM>/` to stay within `max_total_bytes` (oldest modified
/// first) and cleans orphan `.part` files older than `ORPHAN_PART_MAX_AGE`.
pub fn prune_attachments_dir(
    root_dir: &Path,
    preserve: &HashSet<PathBuf>,
    max_total_bytes: u64,
) {
    let now = SystemTime::now();
    let mut files: Vec<(PathBuf, u64, SystemTime)> = Vec::new();
    let mut total_bytes: u64 = 0;

    let Ok(buckets) = fs::read_dir(root_dir) else {
        return;
    };
    for bucket in buckets.flatten() {
        let bucket_path = bucket.path();
        let Ok(bucket_meta) = fs::symlink_metadata(&bucket_path) else {
            continue;
        };
        if !bucket_meta.is_dir() || bucket_meta.file_type().is_symlink() {
            continue;
        }
        let Ok(entries) = fs::read_dir(&bucket_path) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(meta) = fs::symlink_metadata(&path) else {
                continue;
            };
            if !meta.is_file() || meta.file_type().is_symlink() {
                continue;
            }
            let modified = meta.modified().unwrap_or(UNIX_EPOCH);
            let is_part = path
                .extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| e.eq_ignore_ascii_case("part"));
            if is_part {
                if !preserve.contains(&path)
                    && now
                        .duration_since(modified)
                        .is_ok_and(|age| age >= ORPHAN_PART_MAX_AGE)
                {
                    let _ = fs::remove_file(&path);
                }
                continue;
            }
            let size = meta.len();
            total_bytes = total_bytes.saturating_add(size);
            files.push((path, size, modified));
        }
    }

    if total_bytes <= max_total_bytes {
        return;
    }

    files.sort_by_key(|(_, _, modified)| *modified);
    let mut touched_dirs: HashSet<PathBuf> = HashSet::new();
    for (path, size, _) in files {
        if total_bytes <= max_total_bytes {
            break;
        }
        if preserve.contains(&path) {
            continue;
        }
        if fs::remove_file(&path).is_ok() {
            total_bytes = total_bytes.saturating_sub(size);
            if let Some(parent) = path.parent() {
                touched_dirs.insert(parent.to_path_buf());
            }
        }
    }

    for dir in touched_dirs {
        if dir != root_dir
            && fs::read_dir(&dir)
                .map(|mut rd| rd.next().is_none())
                .unwrap_or(false)
        {
            let _ = fs::remove_dir(&dir);
        }
    }
}

fn sanitize_attachment_filename(raw_filename: &str, media_type: &str) -> String {
    let base = Path::new(raw_filename)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .trim();

    let raw_ext = Path::new(base)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("");
    let safe_ext: String = raw_ext
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .take(16)
        .collect::<String>()
        .to_ascii_lowercase();

    let fallback_ext = match media_type.trim().to_ascii_lowercase().as_str() {
        "image/jpeg" => "jpg",
        "image/png" => "png",
        "image/webp" => "webp",
        "image/gif" => "gif",
        "image/heic" => "heic",
        "video/mp4" => "mp4",
        "video/quicktime" => "mov",
        "video/webm" => "webm",
        "application/pdf" => "pdf",
        "text/plain" => "txt",
        "application/json" => "json",
        "application/zip" => "zip",
        _ => "bin",
    };
    let ext = if safe_ext.is_empty() || safe_ext == "part" {
        fallback_ext.to_string()
    } else {
        safe_ext
    };

    let raw_stem = Path::new(base)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    let safe_stem: String = raw_stem
        .chars()
        .filter(|c| !c.is_control() && !matches!(c, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|'))
        .map(|c| if c.is_whitespace() { '_' } else { c })
        .take(40)
        .collect::<String>()
        .trim_matches(|c: char| c == '.' || c == '_' || c == '-')
        .to_string();

    let id = Uuid::new_v4();
    if safe_stem.is_empty() {
        format!("{id}.{ext}")
    } else {
        format!("{id}-{safe_stem}.{ext}")
    }
}

struct ActiveUpload {
    part_path: PathBuf,
    final_path: PathBuf,
    filename: String,
    media_type: String,
    expected_size: u64,
    bytes_written: u64,
    file: File,
    hasher: Sha256,
}

/// Manages bounded, streaming binary E2EE attachment uploads for a single
/// `file_attach` session, writing directly into `~/.adeck/attachments/remote/YYYY-MM/`
/// with `0600` permissions and automatic `.part` cleanup on abort or drop.
pub struct RemoteAttachmentUploadManager {
    root_dir: PathBuf,
    active: HashMap<String, ActiveUpload>,
}

impl RemoteAttachmentUploadManager {
    pub fn new(root_dir: PathBuf) -> Self {
        Self {
            root_dir,
            active: HashMap::new(),
        }
    }

    pub fn begin_upload(&mut self, params: &Value) -> Value {
        let req_id = params.get("req_id").and_then(Value::as_i64).unwrap_or(0);
        let upload_id = params
            .get("upload_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty() && s.len() <= 128)
            .unwrap_or("")
            .to_string();
        if upload_id.is_empty() {
            return upload_error(req_id, None, "invalid_attachment");
        }
        if self.active.contains_key(&upload_id) {
            return upload_error(req_id, Some(&upload_id), "duplicate_upload");
        }
        if self.active.len() >= MAX_CONCURRENT_UPLOADS_PER_SESSION {
            return upload_error(req_id, Some(&upload_id), "too_many_uploads");
        }
        let Some(size) = params.get("size").and_then(Value::as_u64) else {
            return upload_error(req_id, Some(&upload_id), "invalid_attachment");
        };
        if size == 0 {
            return upload_error(req_id, Some(&upload_id), "empty_file");
        }
        if size > MAX_UPLOAD_FILE_BYTES {
            return upload_error(req_id, Some(&upload_id), "file_too_large");
        }

        let filename = params
            .get("filename")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty() && s.len() <= MAX_NAME_BYTES)
            .unwrap_or("attachment")
            .to_string();
        let media_type = params
            .get("media_type")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty() && s.len() <= 128)
            .unwrap_or("application/octet-stream")
            .to_string();

        let month_bucket = chrono::Utc::now().format("%Y-%m").to_string();
        let bucket_dir = self.root_dir.join(month_bucket);
        if fs::create_dir_all(&self.root_dir).is_err() {
            return upload_error(req_id, Some(&upload_id), "write_failed");
        }
        set_private_permissions(&self.root_dir, 0o700);
        if fs::create_dir_all(&bucket_dir).is_err() {
            return upload_error(req_id, Some(&upload_id), "write_failed");
        }
        set_private_permissions(&bucket_dir, 0o700);

        let final_name = sanitize_attachment_filename(&filename, &media_type);
        let final_path = bucket_dir.join(&final_name);
        let part_path = bucket_dir.join(format!("{}.part", Uuid::new_v4()));

        let Ok(file) = File::create(&part_path) else {
            return upload_error(req_id, Some(&upload_id), "write_failed");
        };
        set_private_permissions(&part_path, 0o600);

        self.active.insert(
            upload_id.clone(),
            ActiveUpload {
                part_path,
                final_path,
                filename,
                media_type,
                expected_size: size,
                bytes_written: 0,
                file,
                hasher: Sha256::new(),
            },
        );

        json!({
            "type": "upload_ack",
            "req_id": req_id,
            "upload_id": upload_id,
            "accepted_offset": 0,
            "max_chunk_bytes": MAX_CHUNK_BYTES,
            "max_file_bytes": MAX_UPLOAD_FILE_BYTES,
        })
    }

    pub fn write_chunk_frame(&mut self, frame: &[u8]) -> Value {
        if frame.len() < 4 {
            return upload_error(0, None, "invalid_chunk_frame");
        }
        let meta_len = u32::from_be_bytes([frame[0], frame[1], frame[2], frame[3]]) as usize;
        if meta_len == 0 || 4 + meta_len > frame.len() {
            return upload_error(0, None, "invalid_chunk_frame");
        }
        let Ok(meta) = serde_json::from_slice::<Value>(&frame[4..4 + meta_len]) else {
            return upload_error(0, None, "invalid_chunk_frame");
        };
        let req_id = meta.get("req_id").and_then(Value::as_i64).unwrap_or(0);
        let kind = meta.get("type").and_then(Value::as_str).unwrap_or("");
        let upload_id = meta
            .get("upload_id")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        if kind != "upload_chunk" || upload_id.is_empty() {
            return upload_error(req_id, None, "invalid_chunk_frame");
        }
        let Some(offset) = meta.get("offset").and_then(Value::as_u64) else {
            return upload_error(req_id, Some(&upload_id), "invalid_offset");
        };
        let payload = &frame[4 + meta_len..];
        if payload.is_empty() || payload.len() > MAX_UPLOAD_CHUNK_BYTES {
            return upload_error(req_id, Some(&upload_id), "invalid_chunk_size");
        }

        let Some(entry) = self.active.get_mut(&upload_id) else {
            return upload_error(req_id, Some(&upload_id), "upload_not_found");
        };
        if offset != entry.bytes_written {
            return upload_error(req_id, Some(&upload_id), "offset_mismatch");
        }
        let next_total = entry.bytes_written.saturating_add(payload.len() as u64);
        if next_total > entry.expected_size {
            self.abort_by_id(&upload_id);
            return upload_error(req_id, Some(&upload_id), "file_too_large");
        }

        if entry.file.write_all(payload).is_err() {
            self.abort_by_id(&upload_id);
            return upload_error(req_id, Some(&upload_id), "write_failed");
        }
        entry.hasher.update(payload);
        entry.bytes_written = next_total;

        json!({
            "type": "upload_ack",
            "req_id": req_id,
            "upload_id": upload_id,
            "accepted_offset": next_total,
        })
    }

    pub fn finish_upload(&mut self, params: &Value, max_total_bytes: u64) -> Value {
        let req_id = params.get("req_id").and_then(Value::as_i64).unwrap_or(0);
        let upload_id = params
            .get("upload_id")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        if upload_id.is_empty() {
            return upload_error(req_id, None, "upload_not_found");
        }
        let Some(mut entry) = self.active.remove(&upload_id) else {
            return upload_error(req_id, Some(&upload_id), "upload_not_found");
        };

        if entry.bytes_written != entry.expected_size {
            let _ = fs::remove_file(&entry.part_path);
            return upload_error(req_id, Some(&upload_id), "incomplete_upload");
        }

        if let Some(expected_sha) = params
            .get("sha256")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let actual_sha = hex::encode(entry.hasher.finalize());
            if !actual_sha.eq_ignore_ascii_case(expected_sha) {
                let _ = fs::remove_file(&entry.part_path);
                return upload_error(req_id, Some(&upload_id), "checksum_mismatch");
            }
        }

        if entry.file.flush().is_err() {
            let _ = fs::remove_file(&entry.part_path);
            return upload_error(req_id, Some(&upload_id), "write_failed");
        }
        drop(entry.file);

        if fs::rename(&entry.part_path, &entry.final_path).is_err() {
            let _ = fs::remove_file(&entry.part_path);
            return upload_error(req_id, Some(&upload_id), "write_failed");
        }
        set_private_permissions(&entry.final_path, 0o600);

        let mut preserve = HashSet::new();
        preserve.insert(entry.final_path.clone());
        for active in self.active.values() {
            preserve.insert(active.part_path.clone());
        }
        prune_attachments_dir(&self.root_dir, &preserve, max_total_bytes);

        json!({
            "type": "upload_complete",
            "req_id": req_id,
            "upload_id": upload_id,
            "path": entry.final_path.to_string_lossy(),
            "size": entry.expected_size,
            "filename": entry.filename,
            "media_type": entry.media_type,
        })
    }

    pub fn abort_upload(&mut self, params: &Value) {
        if let Some(upload_id) = params.get("upload_id").and_then(Value::as_str) {
            self.abort_by_id(upload_id);
        }
    }

    fn abort_by_id(&mut self, upload_id: &str) {
        if let Some(entry) = self.active.remove(upload_id) {
            drop(entry.file);
            let _ = fs::remove_file(&entry.part_path);
        }
    }
}

impl Drop for RemoteAttachmentUploadManager {
    fn drop(&mut self) {
        for (_, entry) in self.active.drain() {
            drop(entry.file);
            let _ = fs::remove_file(&entry.part_path);
        }
    }
}

fn upload_error(req_id: i64, upload_id: Option<&str>, code: &str) -> Value {
    let mut obj = json!({
        "type": "upload_error",
        "req_id": req_id,
        "code": code,
    });
    if let Some(uid) = upload_id {
        obj["upload_id"] = json!(uid);
    }
    obj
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

    #[test]
    fn upload_manager_round_trip_sha256_limits_and_cleanup() {
        let root = make_temp_dir();
        let data_dir = root.join(".adeck").join("daemon");
        let attachments_root = remote_attachments_root_dir(&data_dir);
        let mut mgr = RemoteAttachmentUploadManager::new(attachments_root.clone());

        // Reject oversized upload up front.
        let too_big = mgr.begin_upload(&json!({
            "req_id": 1,
            "upload_id": "big-1",
            "filename": "movie.mp4",
            "media_type": "video/mp4",
            "size": MAX_UPLOAD_FILE_BYTES + 1,
        }));
        assert_eq!(too_big["type"], "upload_error");
        assert_eq!(too_big["code"], "file_too_large");

        // Stream a 2-chunk video upload with path-traversal filename sanitized.
        let payload = b"0123456789abcdefghijklmnopqrstuvwxyz";
        let begin = mgr.begin_upload(&json!({
            "req_id": 2,
            "upload_id": "u-1",
            "filename": "../../demo clip.mp4",
            "media_type": "video/mp4",
            "size": payload.len(),
        }));
        assert_eq!(begin["type"], "upload_ack");
        assert_eq!(begin["accepted_offset"], 0);

        let encode_chunk = |req_id: i64, uid: &str, offset: u64, bytes: &[u8]| -> Vec<u8> {
            let meta = serde_json::to_vec(&json!({
                "type": "upload_chunk",
                "req_id": req_id,
                "upload_id": uid,
                "offset": offset,
            }))
            .unwrap();
            let mut frame = Vec::with_capacity(4 + meta.len() + bytes.len());
            frame.extend_from_slice(&(meta.len() as u32).to_be_bytes());
            frame.extend_from_slice(&meta);
            frame.extend_from_slice(bytes);
            frame
        };

        let ack1 = mgr.write_chunk_frame(&encode_chunk(3, "u-1", 0, &payload[..10]));
        assert_eq!(ack1["type"], "upload_ack");
        assert_eq!(ack1["accepted_offset"], 10);

        // Out-of-order offset is rejected without corrupting progress.
        let bad_off = mgr.write_chunk_frame(&encode_chunk(4, "u-1", 0, &payload[..5]));
        assert_eq!(bad_off["type"], "upload_error");
        assert_eq!(bad_off["code"], "offset_mismatch");

        let ack2 = mgr.write_chunk_frame(&encode_chunk(5, "u-1", 10, &payload[10..]));
        assert_eq!(ack2["type"], "upload_ack");
        assert_eq!(ack2["accepted_offset"], payload.len() as u64);

        let digest = hex::encode(Sha256::digest(payload));
        let complete = mgr.finish_upload(
            &json!({
                "req_id": 6,
                "upload_id": "u-1",
                "sha256": digest,
            }),
            1024 * 1024,
        );
        assert_eq!(complete["type"], "upload_complete");
        let saved_path = complete["path"].as_str().unwrap();
        assert!(saved_path.ends_with("-demo_clip.mp4"));
        assert_eq!(fs::read(saved_path).unwrap(), payload);

        // Strict path validator accepts the saved file and rejects paths outside root.
        let validated = validate_uploaded_attachment_path(&data_dir, saved_path).unwrap();
        assert_eq!(validated, fs::canonicalize(saved_path).unwrap());
        assert_eq!(
            validate_uploaded_attachment_path(&data_dir, "/etc/hosts"),
            Err("invalid_attachment")
        );
        assert_eq!(
            format_attachment_line(saved_path, Some("video/mp4")),
            format!("Attached video: {saved_path}")
        );
        assert_eq!(
            format_attachment_line("/tmp/report.pdf", Some("application/pdf")),
            "Attached file: /tmp/report.pdf"
        );

        // Aborted upload removes its temporary .part file.
        let b2 = mgr.begin_upload(&json!({
            "req_id": 7,
            "upload_id": "u-abort",
            "filename": "notes.pdf",
            "media_type": "application/pdf",
            "size": 128,
        }));
        assert_eq!(b2["type"], "upload_ack");
        mgr.abort_upload(&json!({ "upload_id": "u-abort" }));
        assert!(mgr.active.is_empty());

        let _ = fs::remove_dir_all(&root);
    }
}
