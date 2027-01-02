//! Canonical full-text session search snippet extraction, role attribution,
//! and relevance ranking shared across `adeck-daemon`, macOS, iOS, and Web.

use serde::{Deserialize, Serialize};

use crate::ir::TranscriptDocument;

/// Maximum number of snippets returned per matched session by default.
pub const DEFAULT_MAX_SNIPPETS_PER_SESSION: usize = 4;

/// A single matched turn/message excerpt inside a session.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SessionSearchSnippet {
    /// 1-based display turn or message ordinal inside the session.
    pub turn_index: usize,
    /// Normalized role tag: `"user"`, `"assistant"`, `"tool"`, `"diff"`, `"bot"`, or `"title"`.
    pub role: String,
    /// Bounded keyword-in-context excerpt surrounding the first match.
    pub excerpt: String,
    /// Number of query occurrences inside this message/block.
    pub match_count: usize,
    /// Optional Unix timestamp in milliseconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp_ms: Option<i64>,
}

/// Unified search result entry spanning running CLI Agents, Bots, and historical sessions.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct UnifiedSessionSearchEntry {
    pub id: String,
    /// `"running"`, `"bot"`, or `"history"`.
    pub bucket: String,
    /// `"agent"` or `"bot"`.
    pub kind: String,
    /// Canonical Agent source (`"claude"`, `"codex"`, `"antigravity"`, etc.) or `"bot"`.
    pub source: String,
    /// `"terminal"`, `"visual"`, or `"bot"`.
    pub surface_mode: String,
    /// `"working"`, `"attention"`, `"done"`, or `"idle"`.
    pub live_status: String,
    pub title: String,
    pub directory_path: String,
    pub short_directory: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bot_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bot_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub surface_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transcript_path: Option<String>,
    pub last_modified_ms: i64,
    pub total_hits: usize,
    pub title_matched: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub snippets: Vec<SessionSearchSnippet>,
    #[serde(skip_serializing)]
    pub relevance_score: i64,
}

/// Compact display label placed inline beside the session title (e.g. `"adeck1"`).
pub fn short_directory_label(path: &str) -> String {
    let trimmed = path.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return String::new();
    }
    trimmed
        .rsplit('/')
        .next()
        .unwrap_or(trimmed)
        .to_string()
}

/// Counts non-overlapping case-insensitive occurrences of `needle` in `haystack`
/// and returns the char-index of the first match (safe for multi-byte CJK/UTF-8).
pub fn find_case_insensitive_matches(haystack: &str, needle: &str) -> Option<(usize, usize)> {
    let trimmed_needle = needle.trim();
    if trimmed_needle.is_empty() || haystack.is_empty() {
        return None;
    }

    let hay_chars: Vec<char> = haystack.chars().collect();
    let hay_lower: Vec<char> = hay_chars
        .iter()
        .map(|c| c.to_lowercase().next().unwrap_or(*c))
        .collect();
    let needle_lower: Vec<char> = trimmed_needle
        .chars()
        .map(|c| c.to_lowercase().next().unwrap_or(c))
        .collect();

    if needle_lower.is_empty() || needle_lower.len() > hay_lower.len() {
        return None;
    }

    let mut first_pos: Option<usize> = None;
    let mut count = 0usize;
    let mut i = 0usize;
    let nlen = needle_lower.len();
    let limit = hay_lower.len() - nlen;

    while i <= limit {
        if hay_lower[i..i + nlen] == needle_lower[..] {
            if first_pos.is_none() {
                first_pos = Some(i);
            }
            count = count.saturating_add(1);
            i += nlen;
        } else {
            i += 1;
        }
    }

    first_pos.map(|pos| (pos, count))
}

/// Extracts a clean single-paragraph keyword-in-context excerpt around the first
/// case-insensitive occurrence of `needle`, returning `(excerpt, match_count)`.
pub fn extract_text_snippet(
    text: &str,
    needle: &str,
    radius_chars: usize,
) -> Option<(String, usize)> {
    let (first_char_idx, count) = find_case_insensitive_matches(text, needle)?;
    let chars: Vec<char> = text.chars().collect();
    let needle_len = needle.trim().chars().count();
    let start = first_char_idx.saturating_sub(radius_chars);
    let end = (first_char_idx + needle_len + radius_chars + 24).min(chars.len());

    let mut raw: String = chars[start..end].iter().collect();
    raw = collapse_whitespace(&raw);

    let mut excerpt = String::with_capacity(raw.len() + 6);
    if start > 0 {
        excerpt.push('…');
    }
    excerpt.push_str(&raw);
    if end < chars.len() {
        excerpt.push('…');
    }
    Some((excerpt, count))
}

/// Extracts matched turn snippets from a parsed `TranscriptDocument`.
pub fn search_transcript_document(
    doc: &TranscriptDocument,
    needle: &str,
    max_snippets: usize,
) -> (usize, Vec<SessionSearchSnippet>) {
    let trimmed = needle.trim();
    if trimmed.is_empty() || max_snippets == 0 {
        return (0, Vec::new());
    }

    let mut total_hits = 0usize;
    let mut snippets = Vec::new();
    let mut turn_ordinal = 0usize;

    for msg in &doc.messages {
        let normalized_role = normalize_role(&msg.role, &msg.text);
        if normalized_role == "user" || turn_ordinal == 0 {
            turn_ordinal = turn_ordinal.saturating_add(1);
        }
        if let Some((excerpt, count)) = extract_text_snippet(&msg.text, trimmed, 44) {
            total_hits = total_hits.saturating_add(count);
            if snippets.len() < max_snippets {
                snippets.push(SessionSearchSnippet {
                    turn_index: turn_ordinal,
                    role: normalized_role.to_string(),
                    excerpt,
                    match_count: count,
                    timestamp_ms: msg.timestamp_secs.map(|s| (s * 1000.0) as i64),
                });
            }
        }
    }

    (total_hits, snippets)
}

/// Computes unified relevance score: Running > Running Bot > Title match > Multi-body hits > Recency.
pub fn score_unified_search_hit(
    bucket: &str,
    is_active_run: bool,
    title_matched: bool,
    body_hits: usize,
    last_modified_ms: i64,
) -> i64 {
    let bucket_boost: i64 = match bucket {
        "running" => 100_000,
        "bot" if is_active_run => 60_000,
        "bot" => 30_000,
        _ => 0,
    };
    let title_boost: i64 = if title_matched { 10_000 } else { 0 };
    let body_boost: i64 = (body_hits.min(12) as i64) * 600;
    // Scale recency into a small tie-breaker so newer sessions always win within a tier.
    let recency_tie = (last_modified_ms / 60_000).clamp(0, 5_000);
    bucket_boost + title_boost + body_boost + recency_tie
}

fn normalize_role(raw_role: &str, text: &str) -> &'static str {
    let lower = raw_role.trim().to_ascii_lowercase();
    if lower == "user" || lower == "human" {
        return "user";
    }
    if lower == "tool" || lower == "tool_use" || lower == "tool_result" {
        return "tool";
    }
    if text.contains("\n@@ ") || text.starts_with("diff --git") {
        return "diff";
    }
    if lower == "bot" {
        return "bot";
    }
    "assistant"
}

fn collapse_whitespace(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut prev_space = false;
    for ch in input.chars() {
        if ch.is_whitespace() {
            if !prev_space {
                out.push(' ');
                prev_space = true;
            }
        } else {
            out.push(ch);
            prev_space = false;
        }
    }
    out.trim().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ir::TranscriptMessage;

    #[test]
    fn extracts_cjk_and_ascii_case_insensitive_snippets() {
        let text = "手机从 Wi-Fi 切到 5G 后 WebRTC DataChannel 偶尔卡死，请检查 webrtc 重连状态机。";
        let (snippet, count) = extract_text_snippet(text, "webrtc", 10).unwrap();
        assert_eq!(count, 2);
        assert!(snippet.contains("WebRTC"));
        assert!(snippet.starts_with('…'));

        let (cjk_snip, cjk_count) = extract_text_snippet(text, "重连状态机", 8).unwrap();
        assert_eq!(cjk_count, 1);
        assert!(cjk_snip.contains("重连状态机"));
    }

    #[test]
    fn searches_transcript_document_with_turn_indices_and_roles() {
        let doc = TranscriptDocument {
            agent_id: "claude".into(),
            session_id: Some("sess-1".into()),
            model: None,
            messages: vec![
                TranscriptMessage {
                    id: "m1".into(),
                    role: "user".into(),
                    text: "Fix WebRTC reconnect race on iOS".into(),
                    turn_id: None,
                    timestamp_secs: Some(1_700_000_000.0),
                    attachments: vec![],
                },
                TranscriptMessage {
                    id: "m2".into(),
                    role: "assistant".into(),
                    text: "Found stale WebRTC offer callback in RelayTransport.".into(),
                    turn_id: None,
                    timestamp_secs: Some(1_700_000_010.0),
                    attachments: vec![],
                },
                TranscriptMessage {
                    id: "m3".into(),
                    role: "tool".into(),
                    text: "rg WebRTC Mobile/iOS".into(),
                    turn_id: None,
                    timestamp_secs: Some(1_700_000_020.0),
                    attachments: vec![],
                },
            ],
            usage: None,
            turn_timings: vec![],
        };

        let (total, snippets) = search_transcript_document(&doc, "webrtc", 4);
        assert_eq!(total, 3);
        assert_eq!(snippets.len(), 3);
        assert_eq!(snippets[0].role, "user");
        assert_eq!(snippets[0].turn_index, 1);
        assert_eq!(snippets[1].role, "assistant");
        assert_eq!(snippets[2].role, "tool");
    }

    #[test]
    fn relevance_ranks_running_above_bots_and_history() {
        let running = score_unified_search_hit("running", true, false, 1, 100_000);
        let active_bot = score_unified_search_hit("bot", true, true, 2, 100_000);
        let history_title = score_unified_search_hit("history", false, true, 3, 200_000);
        let history_body = score_unified_search_hit("history", false, false, 1, 200_000);

        assert!(running > active_bot);
        assert!(active_bot > history_title);
        assert!(history_title > history_body);
    }

    #[test]
    fn short_directory_label_extracts_leaf_component() {
        assert_eq!(short_directory_label("/Users/dev/Projects/adeck1/"), "adeck1");
        assert_eq!(short_directory_label("adeck-gateway"), "adeck-gateway");
        assert_eq!(short_directory_label(""), "");
    }
}
