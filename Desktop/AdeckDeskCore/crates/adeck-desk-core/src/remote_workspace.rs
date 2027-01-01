//! Cross-platform remote workspace parsing, path normalization, supported
//! remote agent CLI discovery parsing, and deterministic SHA-256 local cache
//! path layout (`<category>/<hostHash>/<pathHash>/<filename>`).

use crate::protocol::{ListDirResult, RemoteDirEntry};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

pub const SUPPORTED_REMOTE_AGENT_CLIS: &[&str] = &[
    "claude",
    "codex",
    "cursor-agent",
    "agent",
    "gemini",
    "agy",
    "opencode",
    "copilot",
    "kimi",
    "kiro",
    "kiro-cli",
    "qodercli",
    "traecli",
    "traex",
    "hermes",
    "pi",
];

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RemoteAgentSessionEntry {
    pub source_id: String,
    pub session_id: String,
    pub title: String,
    pub title_is_summary: bool,
    pub transcript_path: String,
    pub last_modified_secs: f64,
}

/// Normalizes a remote POSIX path by trimming whitespace and trailing slashes
/// (preserving `/` and defaulting empty paths to `~`).
pub fn normalize_remote_path(raw: &str) -> String {
    let mut trimmed = raw.trim().to_string();
    if trimmed.is_empty() {
        return "~".to_string();
    }
    while trimmed.len() > 1 && trimmed.ends_with('/') {
        trimmed.pop();
    }
    trimmed
}

/// Parses a NUL-delimited remote directory listing (`0\0...` or `1\0...`).
pub fn parse_directory_listing(data: &[u8]) -> ListDirResult {
    let mut iter = data.split(|&b| b == 0);
    let Some(first) = iter.next() else {
        return ListDirResult {
            entries: Vec::new(),
            truncated: false,
        };
    };
    let Ok(header) = std::str::from_utf8(first) else {
        return ListDirResult {
            entries: Vec::new(),
            truncated: false,
        };
    };
    let truncated = header == "1";
    let mut entries = Vec::new();

    for chunk in iter {
        if chunk.is_empty() {
            continue;
        }
        let Ok(line) = std::str::from_utf8(chunk) else {
            continue;
        };
        let parts: Vec<&str> = line.splitn(6, '\t').collect();
        if parts.len() != 6 {
            continue;
        }
        entries.push(RemoteDirEntry {
            name: parts[4].to_string(),
            full_path: parts[5].to_string(),
            is_dir: parts[0] == "d",
            is_symlink: parts[1] == "1",
            size: parts[2].parse::<i64>().unwrap_or(0),
            mtime: parts[3].parse::<f64>().unwrap_or(0.0),
        });
    }

    ListDirResult { entries, truncated }
}

/// Parses a NUL-delimited remote agent session list (`source\tid\tmtime\tisSummary\ttitle\tpath`).
pub fn parse_agent_session_list(data: &[u8]) -> Vec<RemoteAgentSessionEntry> {
    let mut entries = Vec::new();
    for chunk in data.split(|&b| b == 0) {
        if chunk.is_empty() {
            continue;
        }
        let Ok(line) = std::str::from_utf8(chunk) else {
            continue;
        };
        let parts: Vec<&str> = line.splitn(6, '\t').collect();
        if parts.len() != 6 {
            continue;
        }
        let source_id = parts[0].trim();
        let session_id = parts[1].trim();
        let mtime = parts[2].parse::<f64>().unwrap_or(0.0);
        let title_is_summary = parts[3] == "1";
        let title = parts[4].trim();
        let path = parts[5].trim();
        if source_id.is_empty() || session_id.is_empty() || path.is_empty() {
            continue;
        }
        entries.push(RemoteAgentSessionEntry {
            source_id: source_id.to_string(),
            session_id: session_id.to_string(),
            title: title.to_string(),
            title_is_summary,
            transcript_path: path.to_string(),
            last_modified_secs: mtime,
        });
    }
    entries
}

/// Filters and deduplicates newline-delimited detected remote agent CLI names
/// against the canonical `SUPPORTED_REMOTE_AGENT_CLIS` allowlist.
pub fn parse_installed_agent_clis(data: &[u8]) -> Vec<String> {
    let Ok(text) = std::str::from_utf8(data) else {
        return Vec::new();
    };
    if text.is_empty() {
        return Vec::new();
    }
    let allowed: HashSet<&str> = SUPPORTED_REMOTE_AGENT_CLIS.iter().copied().collect();
    let mut seen: HashSet<&str> = HashSet::new();
    let mut found = Vec::new();

    for raw_line in text.lines() {
        let token = raw_line.trim();
        if !token.is_empty() && allowed.contains(token) && seen.insert(token) {
            found.push(token.to_string());
        }
    }
    found
}

/// Computes a deterministic, host-isolated relative cache path using the first
/// 8 bytes (16 hex chars) of SHA-256 for both `host_key` and `remote_path`:
/// `<category>/<hostDigest>/<pathDigest>/<safeFileName>`.
pub fn remote_cache_relative_path(
    category: &str,
    host_key: &str,
    remote_path: &str,
    default_filename: &str,
) -> String {
    let host_digest = sha256_prefix8_hex(host_key.as_bytes());
    let path_digest = sha256_prefix8_hex(remote_path.as_bytes());
    let file_name = remote_path
        .rsplit('/')
        .find(|s| !s.is_empty())
        .filter(|s| *s != "." && *s != "..")
        .unwrap_or(default_filename);
    format!("{category}/{host_digest}/{path_digest}/{file_name}")
}

/// FIPS 180-4 SHA-256 digest (pure Rust, zero external dependencies).
pub fn sha256(data: &[u8]) -> [u8; 32] {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];

    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity((data.len() + 9).div_ceil(64) * 64);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for block in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for (i, word) in w[..16].iter_mut().enumerate() {
            let o = i * 4;
            *word = u32::from_be_bytes([block[o], block[o + 1], block[o + 2], block[o + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut out = [0u8; 32];
    for (i, word) in h.iter().enumerate() {
        out[i * 4..(i + 1) * 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

pub fn sha256_prefix8_hex(data: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let digest = sha256(data);
    let mut out = String::with_capacity(16);
    for &b in &digest[..8] {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_matches_nist_abc_vector() {
        let digest = sha256(b"abc");
        let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(
            hex,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn parses_directory_listing_sessions_and_clis() {
        let listing = [
            "1",
            "d\t0\t4096\t1700000000.000\tsrc\t/srv/app/src",
            "f\t0\t128\t1700000001.500\tmy file.swift\t/srv/app/my file.swift",
            "d\t1\t0\t1700000002.000\tlinkdir\t/srv/app/linkdir",
        ]
        .join("\0");
        let parsed = parse_directory_listing(listing.as_bytes());
        assert!(parsed.truncated);
        assert_eq!(parsed.entries.len(), 3);
        assert!(parsed.entries[0].is_dir);
        assert_eq!(parsed.entries[1].name, "my file.swift");
        assert!(parsed.entries[2].is_symlink);

        let sessions = [
            "claude\tsess-1\t1700000100.500\t1\tFix hooks\t/srv/sess-1.jsonl",
            "codex\tsess-2\t1700000050.000\t0\tBuild\t/srv/sess-2.jsonl",
        ]
        .join("\0");
        let parsed_sessions = parse_agent_session_list(sessions.as_bytes());
        assert_eq!(parsed_sessions.len(), 2);
        assert!(parsed_sessions[0].title_is_summary);
        assert!(!parsed_sessions[1].title_is_summary);

        let clis = parse_installed_agent_clis(b"claude\nunknown\nagy\nclaude\ncodex\n");
        assert_eq!(clis, vec!["claude", "agy", "codex"]);

        assert_eq!(normalize_remote_path("/"), "/");
        assert_eq!(normalize_remote_path("/srv/app/"), "/srv/app");
        assert_eq!(normalize_remote_path(""), "~");

        let a = remote_cache_relative_path("remote-files", "alice@hostA", "/srv/app/main.swift", "file");
        let b = remote_cache_relative_path("remote-files", "alice@hostB", "/srv/app/main.swift", "file");
        assert!(a.ends_with("/main.swift"));
        assert_ne!(a, b);
    }
}
