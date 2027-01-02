//! Unified session full-text search across live running Agent instances,
//! Bots (running & historical), and historical CLI Agent transcripts.
//!
//! Exposed over both E2EE Device RPC (`sessions.search`) and local HTTP
//! (`GET /v1/sessions/unified-search`) so macOS, iOS, and Web share one
//! authoritative backend implementation.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use adeck_agent_core::search::{
    DEFAULT_MAX_SNIPPETS_PER_SESSION, SessionSearchSnippet, UnifiedSessionSearchEntry,
    extract_text_snippet, find_case_insensitive_matches, score_unified_search_hit,
    search_transcript_document, short_directory_label,
};
use serde_json::{Value, json};

use crate::agent_api::{AgentCoreService, BotExecutionExclusionFilter};
use crate::provider_registry::ProviderRegistry;

/// Upper bound on on-disk transcripts parsed for body search per request
/// so remote/mobile searches stay responsive under large session histories.
const MAX_HISTORY_BODY_SCANS: usize = 64;
const DEFAULT_LIMIT: usize = 30;
const MAX_LIMIT: usize = 80;

#[derive(Debug, Clone)]
pub struct UnifiedSearchParams {
    pub query: String,
    pub scope: String,
    pub limit: usize,
}

impl UnifiedSearchParams {
    pub fn from_value(params: &Value) -> Self {
        let query = params
            .get("query")
            .or_else(|| params.get("q"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_string();
        let scope = params
            .get("scope")
            .and_then(Value::as_str)
            .unwrap_or("all")
            .trim()
            .to_ascii_lowercase();
        let limit = params
            .get("limit")
            .and_then(Value::as_u64)
            .map(|v| (v as usize).clamp(1, MAX_LIMIT))
            .unwrap_or(DEFAULT_LIMIT);
        Self {
            query,
            scope,
            limit,
        }
    }
}

pub(crate) async fn execute_unified_session_search(
    providers: &Arc<ProviderRegistry>,
    agent_core: &Arc<AgentCoreService>,
    store: &Arc<adeck_daemon_core::StateStore>,
    data_dir: &Path,
    params: UnifiedSearchParams,
) -> Value {
    let query = params.query;
    let scope = match params.scope.as_str() {
        "running" | "bot" | "history" => params.scope,
        _ => "all".to_string(),
    };
    let limit = params.limit.clamp(1, MAX_LIMIT);

    let include_running = scope == "all" || scope == "running";
    let include_bots = scope == "all" || scope == "bot";
    let include_history = scope == "all" || scope == "history";

    let home_dir = PathBuf::from(std::env::var("HOME").unwrap_or_default());
    let live_agents = providers.aggregated_agent_snapshot().agents;

    let mut active_session_ids: HashSet<String> = HashSet::new();
    for agent in &live_agents {
        for key in ["session_id", "resumable_session_id", "provider_session_id", "id"] {
            if let Some(sid) = agent.get(key).and_then(Value::as_str) {
                let trimmed = sid.trim();
                if !trimmed.is_empty() {
                    active_session_ids.insert(trimmed.to_string());
                }
            }
        }
    }

    let history_sessions = if include_history {
        agent_core
            .cached_local_cli_sessions(home_dir.clone())
            .await
            .unwrap_or_default()
    } else {
        Vec::new()
    };

    let store_clone = Arc::clone(store);
    let data_dir_owned = data_dir.to_path_buf();
    let registry = agent_core.registry();
    let query_clone = query.clone();
    let home_for_blocking = home_dir;

    let computed = tokio::task::spawn_blocking(move || {
        let mut entries: Vec<UnifiedSessionSearchEntry> = Vec::new();
        let has_query = !query_clone.is_empty();

        // 1. Live running Agent instances (always searchable, never excluded).
        if include_running {
            for agent in &live_agents {
                let session_id = agent
                    .get("resumable_session_id")
                    .or_else(|| agent.get("session_id"))
                    .or_else(|| agent.get("id"))
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim()
                    .to_string();
                let surface_id = agent
                    .get("surface_id")
                    .or_else(|| agent.get("id"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string);
                let terminal_id = agent
                    .get("terminal_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string);
                let entry_id = if !session_id.is_empty() {
                    session_id.clone()
                } else {
                    surface_id.clone().unwrap_or_default()
                };
                if entry_id.is_empty() {
                    continue;
                }

                let source = agent
                    .get("source")
                    .and_then(Value::as_str)
                    .unwrap_or("agent")
                    .trim()
                    .to_ascii_lowercase();
                let title = agent
                    .get("title")
                    .or_else(|| agent.get("session_title"))
                    .or_else(|| agent.get("display_name"))
                    .and_then(Value::as_str)
                    .unwrap_or("Agent")
                    .trim()
                    .to_string();
                let cwd = agent
                    .get("cwd")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim()
                    .to_string();
                let short_dir = short_directory_label(&cwd);
                let raw_status = agent
                    .get("status")
                    .and_then(Value::as_str)
                    .unwrap_or("idle");
                let live_status = normalize_live_status(raw_status);
                let is_visual = agent
                    .get("is_visual")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let transcript_path = agent
                    .get("transcript_path")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string);
                let last_modified_ms = agent
                    .get("last_activity_ms")
                    .or_else(|| agent.get("updated_at_ms"))
                    .and_then(Value::as_i64)
                    .unwrap_or_else(|| chrono::Utc::now().timestamp_millis());

                let mut title_hits = 0usize;
                let mut body_hits = 0usize;
                let mut snippets: Vec<SessionSearchSnippet> = Vec::new();

                if has_query {
                    if let Some((_, c)) = find_case_insensitive_matches(&title, &query_clone) {
                        title_hits = title_hits.saturating_add(c);
                    }
                    if let Some((_, c)) = find_case_insensitive_matches(&cwd, &query_clone) {
                        title_hits = title_hits.saturating_add(c);
                    }
                    if let Some((_, c)) = find_case_insensitive_matches(&source, &query_clone) {
                        title_hits = title_hits.saturating_add(c);
                    }

                    // Search live preview/tool hint first (instant, zero disk I/O).
                    for (field, role) in [
                        ("last_prompt", "user"),
                        ("assistant_preview", "assistant"),
                        ("current_tool", "tool"),
                    ] {
                        if let Some(val) = agent.get(field).and_then(Value::as_str)
                            && let Some((excerpt, c)) =
                                extract_text_snippet(val, &query_clone, 44)
                        {
                            body_hits = body_hits.saturating_add(c);
                            if snippets.len() < DEFAULT_MAX_SNIPPETS_PER_SESSION {
                                snippets.push(SessionSearchSnippet {
                                    turn_index: 1,
                                    role: role.to_string(),
                                    excerpt,
                                    match_count: c,
                                    timestamp_ms: Some(last_modified_ms),
                                });
                            }
                        }
                    }

                    // Parse live transcript via canonical `adeck-agent-core` when available.
                    if let Some(ref tp) = transcript_path
                        && let Some(doc) = registry.parse_transcript(&source, Path::new(tp))
                    {
                        let (doc_hits, doc_snips) = search_transcript_document(
                            &doc,
                            &query_clone,
                            DEFAULT_MAX_SNIPPETS_PER_SESSION,
                        );
                        if doc_hits > 0 {
                            body_hits = doc_hits;
                            snippets = doc_snips;
                        }
                    }

                    if title_hits == 0 && body_hits == 0 {
                        continue;
                    }
                } else if let Some(preview) = agent
                    .get("assistant_preview")
                    .or_else(|| agent.get("last_prompt"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    snippets.push(SessionSearchSnippet {
                        turn_index: 1,
                        role: "assistant".to_string(),
                        excerpt: truncate_preview(preview, 110),
                        match_count: 0,
                        timestamp_ms: Some(last_modified_ms),
                    });
                }

                let total_hits = title_hits.saturating_add(body_hits);
                let score = score_unified_search_hit(
                    "running",
                    live_status == "working" || live_status == "attention",
                    title_hits > 0,
                    body_hits,
                    last_modified_ms,
                );
                entries.push(UnifiedSessionSearchEntry {
                    id: entry_id,
                    bucket: "running".to_string(),
                    kind: "agent".to_string(),
                    source,
                    surface_mode: if is_visual {
                        "visual".to_string()
                    } else {
                        "terminal".to_string()
                    },
                    live_status: live_status.to_string(),
                    title,
                    directory_path: cwd,
                    short_directory: short_dir,
                    bot_id: None,
                    bot_name: None,
                    surface_id,
                    terminal_id,
                    transcript_path,
                    last_modified_ms,
                    total_hits,
                    title_matched: title_hits > 0,
                    snippets,
                    relevance_score: score,
                });
            }
        }

        // 2. Bots sessions (active & historical) from `adeck-daemon-core` StateStore.
        if include_bots {
            let bot_profiles = store_clone.list_agents().unwrap_or_default();
            let bot_name_by_id: HashMap<String, String> = bot_profiles
                .into_iter()
                .map(|b| (b.id, b.name))
                .collect();
            let sessions = store_clone.list_sessions(None, 80).unwrap_or_default();
            let active_dispatches = store_clone
                .list_dispatches(None, true, 50)
                .unwrap_or_default();
            let active_bot_sessions: HashSet<String> = active_dispatches
                .into_iter()
                .map(|d| d.session_id)
                .collect();

            let fts_hits = if has_query {
                store_clone
                    .search_sessions(&query_clone, 60)
                    .unwrap_or_default()
            } else {
                Vec::new()
            };
            let mut hits_by_session: HashMap<String, Vec<adeck_daemon_core::SessionSearchHit>> =
                HashMap::new();
            for hit in fts_hits {
                hits_by_session
                    .entry(hit.session_id.clone())
                    .or_default()
                    .push(hit);
            }

            for sess in sessions {
                let bot_id = sess.agent_id.clone();
                let bot_name = bot_id
                    .as_deref()
                    .and_then(|id| bot_name_by_id.get(id))
                    .cloned()
                    .unwrap_or_else(|| "Bot".to_string());
                let title = if sess.title.trim().is_empty() {
                    bot_name.clone()
                } else {
                    sess.title.trim().to_string()
                };
                let dir = sess.default_workspace.clone().unwrap_or_default();
                let is_active = active_bot_sessions.contains(&sess.id);
                let live_status = if is_active { "working" } else { "idle" };
                let last_modified_ms = sess.updated_at.timestamp_millis();

                let mut title_hits = 0usize;
                let mut body_hits = 0usize;
                let mut snippets = Vec::new();

                if has_query {
                    if let Some((_, c)) = find_case_insensitive_matches(&title, &query_clone) {
                        title_hits = title_hits.saturating_add(c);
                    }
                    if let Some((_, c)) = find_case_insensitive_matches(&bot_name, &query_clone) {
                        title_hits = title_hits.saturating_add(c);
                    }
                    if let Some((_, c)) = find_case_insensitive_matches(&dir, &query_clone) {
                        title_hits = title_hits.saturating_add(c);
                    }
                    if let Some(msg_hits) = hits_by_session.remove(&sess.id) {
                        for (idx, h) in msg_hits.into_iter().enumerate() {
                            let (excerpt, count) =
                                extract_text_snippet(&h.snippet, &query_clone, 44)
                                    .unwrap_or_else(|| (truncate_preview(&h.snippet, 120), 1));
                            body_hits = body_hits.saturating_add(count);
                            if snippets.len() < DEFAULT_MAX_SNIPPETS_PER_SESSION {
                                let role = if h.role.eq_ignore_ascii_case("user") {
                                    "user"
                                } else {
                                    "bot"
                                };
                                snippets.push(SessionSearchSnippet {
                                    turn_index: idx + 1,
                                    role: role.to_string(),
                                    excerpt,
                                    match_count: count,
                                    timestamp_ms: Some(h.created_at.timestamp_millis()),
                                });
                            }
                        }
                    }
                    if title_hits == 0 && body_hits == 0 {
                        continue;
                    }
                }

                let total_hits = title_hits.saturating_add(body_hits);
                let score = score_unified_search_hit(
                    "bot",
                    is_active,
                    title_hits > 0,
                    body_hits,
                    last_modified_ms,
                );
                entries.push(UnifiedSessionSearchEntry {
                    id: sess.id,
                    bucket: "bot".to_string(),
                    kind: "bot".to_string(),
                    source: "bot".to_string(),
                    surface_mode: "bot".to_string(),
                    live_status: live_status.to_string(),
                    title,
                    directory_path: dir,
                    short_directory: bot_name.clone(),
                    bot_id,
                    bot_name: Some(bot_name),
                    surface_id: None,
                    terminal_id: None,
                    transcript_path: None,
                    last_modified_ms,
                    total_hits,
                    title_matched: title_hits > 0,
                    snippets,
                    relevance_score: score,
                });
            }
        }

        // 3. Historical CLI Agent sessions via canonical `adeck-agent-core`.
        if include_history {
            let exclusion = BotExecutionExclusionFilter::from_store(
                &store_clone,
                &data_dir_owned,
                &home_for_blocking,
            );
            let mut body_scans = 0usize;

            for sess in history_sessions {
                if sess.workspace_path.is_empty()
                    || sess.session_id.is_empty()
                    || sess.is_bot_coordinator
                    || active_session_ids.contains(&sess.session_id)
                    || exclusion.matches(
                        &sess.session_id,
                        &sess.workspace_path,
                        &sess.transcript_path,
                        &sess.title,
                    )
                {
                    continue;
                }

                let last_modified_ms = sess.last_modified_secs.saturating_mul(1000);
                let short_dir = short_directory_label(&sess.workspace_path);
                let title = if sess.title.trim().is_empty() {
                    sess.session_id.chars().take(8).collect()
                } else {
                    sess.title.trim().to_string()
                };

                let mut title_hits = 0usize;
                let mut body_hits = 0usize;
                let mut snippets = Vec::new();

                if has_query {
                    if let Some((_, c)) = find_case_insensitive_matches(&title, &query_clone) {
                        title_hits = title_hits.saturating_add(c);
                    }
                    if let Some((_, c)) =
                        find_case_insensitive_matches(&sess.workspace_path, &query_clone)
                    {
                        title_hits = title_hits.saturating_add(c);
                    }
                    if let Some((_, c)) =
                        find_case_insensitive_matches(&sess.provider, &query_clone)
                    {
                        title_hits = title_hits.saturating_add(c);
                    }

                    // Always parse transcript for title-matched hits (to enrich snippets)
                    // plus a bounded top-N recency window for body-only matches.
                    let should_scan_body = !sess.transcript_path.is_empty()
                        && (title_hits > 0 || body_scans < MAX_HISTORY_BODY_SCANS);
                    if should_scan_body {
                        body_scans = body_scans.saturating_add(1);
                        if let Some(doc) =
                            registry.parse_transcript(&sess.provider, Path::new(&sess.transcript_path))
                        {
                            let (doc_hits, doc_snips) = search_transcript_document(
                                &doc,
                                &query_clone,
                                DEFAULT_MAX_SNIPPETS_PER_SESSION,
                            );
                            body_hits = doc_hits;
                            snippets = doc_snips;
                        }
                    }

                    if title_hits == 0 && body_hits == 0 {
                        continue;
                    }
                } else if entries.len() >= limit.saturating_add(24) {
                    break;
                }

                let total_hits = title_hits.saturating_add(body_hits);
                let score = score_unified_search_hit(
                    "history",
                    false,
                    title_hits > 0,
                    body_hits,
                    last_modified_ms,
                );
                entries.push(UnifiedSessionSearchEntry {
                    id: sess.session_id,
                    bucket: "history".to_string(),
                    kind: "agent".to_string(),
                    source: sess.provider,
                    surface_mode: "terminal".to_string(),
                    live_status: "idle".to_string(),
                    title,
                    directory_path: sess.workspace_path,
                    short_directory: short_dir,
                    bot_id: None,
                    bot_name: None,
                    surface_id: None,
                    terminal_id: None,
                    transcript_path: if sess.transcript_path.is_empty() {
                        None
                    } else {
                        Some(sess.transcript_path)
                    },
                    last_modified_ms,
                    total_hits,
                    title_matched: title_hits > 0,
                    snippets,
                    relevance_score: score,
                });
            }
        }

        entries.sort_by(|a, b| {
            b.relevance_score
                .cmp(&a.relevance_score)
                .then_with(|| b.last_modified_ms.cmp(&a.last_modified_ms))
        });
        let total_count = entries.len();
        entries.truncate(limit);
        (total_count, entries)
    })
    .await
    .unwrap_or_default();

    json!({
        "query": query,
        "scope": scope,
        "total_count": computed.0,
        "items": computed.1,
    })
}

fn normalize_live_status(raw: &str) -> &'static str {
    match raw.trim().to_ascii_lowercase().as_str() {
        "running" | "working" | "thinking" | "processing" => "working",
        "waiting" | "approval" | "needs_attention" | "permission" | "question" | "waiting_approval" => {
            "attention"
        }
        "done" | "completed" | "unseen" => "done",
        _ => "idle",
    }
}

fn truncate_preview(text: &str, max_chars: usize) -> String {
    let single_line: String = text
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    let mut chars = single_line.chars();
    let head: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        format!("{head}…")
    } else {
        head
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use adeck_daemon_core::{ChannelKind, EngineConfig};
    use uuid::Uuid;

    #[tokio::test]
    async fn unified_search_returns_matching_bot_sessions_with_snippets() {
        let tmp = std::env::temp_dir().join(format!("adeck-unified-search-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).unwrap();
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let ctx = crate::state::AppContext::initialize(cfg).unwrap();

        let (sess, _) = ctx
            .store
            .resolve_or_create_session(
                "mac:test-unified",
                &[],
                None,
                ChannelKind::MacClient,
                &json!({}),
                Some("Gateway WebRTC Alert"),
                None,
                Some("/tmp/adeck-gateway"),
                None,
            )
            .unwrap();
        ctx.store
            .append_message(
                &sess.id,
                None,
                "assistant",
                "Detected WebRTC TURN reconnect spike after switching to 5G.",
                &json!({}),
            )
            .unwrap();

        let resp = execute_unified_session_search(
            &ctx.providers,
            &ctx.agent_core,
            &ctx.store,
            &tmp,
            UnifiedSearchParams {
                query: "WebRTC".into(),
                scope: "bot".into(),
                limit: 20,
            },
        )
        .await;

        let items = resp["items"].as_array().unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0]["bucket"], "bot");
        assert_eq!(items[0]["id"], sess.id);
        assert!(items[0]["total_hits"].as_u64().unwrap() >= 2);
        let snippets = items[0]["snippets"].as_array().unwrap();
        assert_eq!(snippets.len(), 1);
        assert!(snippets[0]["excerpt"].as_str().unwrap().contains("WebRTC"));

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
