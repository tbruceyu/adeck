use serde::{Deserialize, Serialize};
use thiserror::Error;

/// Protocol version spoken by `RemoteSshChannel` and the ephemeral remote helper.
pub const PROTOCOL_VERSION: u32 = 1;

/// Maximum JSON header size per frame (256 KiB).
pub const MAX_HEADER_BYTES: usize = 256 * 1024;

/// Maximum binary payload size per single frame (25 MiB).
pub const MAX_PAYLOAD_BYTES: usize = 25 * 1024 * 1024;

/// Hard per-image upload limit (20 MiB).
pub const MAX_SINGLE_IMAGE_BYTES: usize = 20 * 1024 * 1024;

/// Hard per-paste/drop multi-image batch limit (50 MiB).
pub const MAX_BATCH_IMAGE_BYTES: usize = 50 * 1024 * 1024;

/// Raw clipboard PNG threshold above which Retina captures should auto-compress (15 MiB).
pub const CLIPBOARD_AUTO_COMPRESS_THRESHOLD_BYTES: usize = 15 * 1024 * 1024;

/// Chunk size for streamed image uploads (256 KiB), enabling low-memory
/// transfers, live progress updates, and fast cancellation.
pub const UPLOAD_CHUNK_BYTES: usize = 256 * 1024;

/// Maximum remote files retained in `~/.cache/adeck/pasted-images/`.
pub const MAX_RETAINED_REMOTE_IMAGES: usize = 50;

/// Retention window for remote pasted images (24 hours).
pub const REMOTE_IMAGE_TTL_SECS: u64 = 24 * 60 * 60;

pub const SUPPORTED_IMAGE_EXTENSIONS: &[&str] = &[
    "png", "jpg", "jpeg", "gif", "webp", "bmp", "tif", "tiff", "heic", "heif", "avif",
];

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum ChannelError {
    #[error("{0}")]
    ChannelUnavailable(String),
    #[error("Rejected unauthorized peer connection")]
    UnauthorizedPeer,
    #[error("Remote SSH channel handshake failed: {0}")]
    HandshakeFailed(String),
    #[error("Image is too large ({bytes} bytes, limit {limit} bytes)")]
    PayloadTooLarge { bytes: usize, limit: usize },
    #[error("Selected images exceed total limit ({bytes} bytes, limit {limit} bytes)")]
    BatchTooLarge { bytes: usize, limit: usize },
    #[error("Unsupported or corrupted image data")]
    InvalidImageData,
    #[error("Upload cancelled")]
    Cancelled,
    #[error("Remote operation timed out")]
    Timeout,
    #[error("Remote SSH channel disconnected")]
    Disconnected,
    #[error("{0}")]
    RemoteError(String),
    #[error("{0}")]
    ProtocolViolation(String),
    #[error("I/O error: {0}")]
    Io(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HelloInfo {
    pub uid: i64,
    pub home_dir: String,
    pub image_cache_dir: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UploadImageResult {
    pub remote_path: String,
    pub byte_count: usize,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RemoteFileStat {
    pub exists: bool,
    pub is_dir: bool,
    pub size: i64,
    pub mtime: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RemoteDirEntry {
    pub name: String,
    pub full_path: String,
    pub is_dir: bool,
    pub is_symlink: bool,
    pub size: i64,
    pub mtime: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ListDirResult {
    pub entries: Vec<RemoteDirEntry>,
    pub truncated: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub enum WriteFileResult {
    Saved { new_mtime: f64 },
    Conflict { remote_mtime: f64 },
    Failed(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteGitResult {
    pub status: i32,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteGitOperation {
    pub kind: String,
    pub current: Option<i64>,
    pub total: Option<i64>,
}

/// Strictly single-quote a string for POSIX `sh`.
pub fn shell_quote_posix(value: &str) -> String {
    let mut out = String::with_capacity(value.len() + 2);
    out.push('\'');
    for ch in value.chars() {
        if ch == '\'' {
            out.push_str("'\\''");
        } else {
            out.push(ch);
        }
    }
    out.push('\'');
    out
}

/// Formats a path cleanly for pasting into an interactive shell or Agent CLI prompt,
/// quoting only when whitespace or shell metacharacters are present.
pub fn format_path_for_terminal_paste(path: &str) -> String {
    let is_safe = !path.is_empty()
        && path.bytes().all(|b| {
            b.is_ascii_alphanumeric()
                || matches!(b, b'/' | b'.' | b'_' | b'-' | b'+' | b':' | b'@' | b'~')
        });
    if is_safe {
        path.to_string()
    } else {
        shell_quote_posix(path)
    }
}

/// Validates that `data` starts with a recognized raster image header so
/// arbitrary binaries or scripts cannot be smuggled through `upload_image`.
pub fn detect_image_extension(data: &[u8]) -> Option<&'static str> {
    if data.len() < 12 {
        return None;
    }
    // PNG: 89 50 4E 47 0D 0A 1A 0A
    if data.starts_with(b"\x89PNG\r\n\x1a\n") {
        return Some("png");
    }
    // JPEG: FF D8 FF
    if data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
        return Some("jpg");
    }
    // GIF87a / GIF89a
    if data.starts_with(b"GIF87a") || data.starts_with(b"GIF89a") {
        return Some("gif");
    }
    // WEBP: RIFF....WEBP
    if &data[0..4] == b"RIFF" && &data[8..12] == b"WEBP" {
        return Some("webp");
    }
    // BMP: BM
    if &data[0..2] == b"BM" {
        return Some("bmp");
    }
    // TIFF: II*\0 or MM\0*
    if &data[0..4] == b"II*\x00" || &data[0..4] == b"MM\x00*" {
        return Some("tiff");
    }
    // ISO BMFF (HEIC / HEIF / AVIF): ....ftyp<brand>
    if &data[4..8] == b"ftyp" {
        let brand = std::str::from_utf8(&data[8..12]).ok()?.to_ascii_lowercase();
        if matches!(brand.as_str(), "heic" | "heix" | "hevc" | "hevx" | "mif1" | "msf1") {
            return Some("heic");
        }
        if matches!(brand.as_str(), "avif" | "avis") {
            return Some("avif");
        }
    }
    None
}

/// Returns whether `ext` is in the supported image extension allowlist.
pub fn is_supported_image_extension(ext: &str) -> bool {
    let normalized = ext.trim().trim_start_matches('.').to_ascii_lowercase();
    SUPPORTED_IMAGE_EXTENSIONS.contains(&normalized.as_str())
}

/// Generates an ASCII-only, shell-safe remote image filename such as
/// `pasted-20261230-130500-a1b2c3d4.png`. Never trusts raw local filenames.
pub fn make_safe_remote_image_filename(preferred_extension: &str, random_token: Option<&str>) -> String {
    let lower = preferred_extension
        .trim()
        .trim_start_matches('.')
        .to_ascii_lowercase();
    let ext = if SUPPORTED_IMAGE_EXTENSIONS.contains(&lower.as_str()) {
        lower.as_str()
    } else {
        "png"
    };

    let stamp = utc_timestamp_compact();
    let raw_suffix = match random_token {
        Some(t) => t.to_string(),
        None => random_hex(4),
    };
    let clean: String = raw_suffix
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .take(8)
        .map(|c| c.to_ascii_lowercase())
        .collect();
    let safe_suffix = if clean.is_empty() {
        "00000000".to_string()
    } else {
        clean
    };
    format!("pasted-{stamp}-{safe_suffix}.{ext}")
}

/// Generates `byte_len` cryptographic random bytes encoded as lowercase hex.
pub fn random_hex(byte_len: usize) -> String {
    let mut buf = vec![0u8; byte_len];
    let _ = getrandom::fill(&mut buf);
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(byte_len * 2);
    for b in buf {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

/// Generates a 256-bit (64 hex char) cryptographic random session token.
pub fn generate_session_token_hex() -> String {
    random_hex(32)
}

/// Encodes one length-prefixed binary frame:
/// `[u32_be header_len][header_json][optional payload]`
pub fn encode_frame(
    mut header: serde_json::Map<String, serde_json::Value>,
    payload: &[u8],
) -> Result<Vec<u8>, ChannelError> {
    if !payload.is_empty() {
        header.insert(
            "payload_bytes".to_string(),
            serde_json::Value::from(payload.len() as u64),
        );
    }
    let header_bytes = serde_json::to_vec(&serde_json::Value::Object(header))
        .map_err(|e| ChannelError::ProtocolViolation(e.to_string()))?;
    if header_bytes.len() > MAX_HEADER_BYTES {
        return Err(ChannelError::ProtocolViolation(
            "Header exceeds maximum size".to_string(),
        ));
    }
    if payload.len() > MAX_PAYLOAD_BYTES {
        return Err(ChannelError::PayloadTooLarge {
            bytes: payload.len(),
            limit: MAX_PAYLOAD_BYTES,
        });
    }
    let mut out = Vec::with_capacity(4 + header_bytes.len() + payload.len());
    out.extend_from_slice(&(header_bytes.len() as u32).to_be_bytes());
    out.extend_from_slice(&header_bytes);
    out.extend_from_slice(payload);
    Ok(out)
}

fn utc_timestamp_compact() -> String {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    // Civil date conversion (Howard Hinnant's algorithm) avoids extra chrono dependency.
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let hour = rem / 3600;
    let minute = (rem % 3600) / 60;
    let second = rem % 60;

    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}{m:02}{d:02}-{hour:02}{minute:02}{second:02}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_magic_bytes_and_rejects_scripts() {
        let png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";
        assert_eq!(detect_image_extension(png), Some("png"));
        assert_eq!(detect_image_extension(b"\xff\xd8\xff\xe00000000000"), Some("jpg"));
        assert_eq!(detect_image_extension(b"GIF89a00000000"), Some("gif"));
        assert_eq!(detect_image_extension(b"RIFF1234WEBP0000"), Some("webp"));
        assert_eq!(detect_image_extension(b"#!/bin/sh\nrm -rf /\n"), None);
        assert_eq!(detect_image_extension(b"short"), None);
    }

    #[test]
    fn sanitizes_filename_and_quotes_paths() {
        let name = make_safe_remote_image_filename("png; rm -rf ~", Some("AbC12345"));
        assert!(name.starts_with("pasted-"));
        assert!(name.ends_with("-abc12345.png"));
        assert!(!name.contains(';'));
        assert!(!name.contains(' '));

        assert_eq!(
            format_path_for_terminal_paste("/home/dev/.cache/adeck/pasted-images/p.png"),
            "/home/dev/.cache/adeck/pasted-images/p.png"
        );
        assert_eq!(
            format_path_for_terminal_paste("/tmp/my image's.png"),
            "'/tmp/my image'\\''s.png'"
        );
    }
}
