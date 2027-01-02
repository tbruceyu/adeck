use serde::{Deserialize, Serialize};

use crate::argv::{
    append_non_interactive_args_with_pre_resume, permission_mode_flags,
    resolve_model_and_effort_flags,
};
use crate::ir::TranscriptMessage;
use crate::manifest::AgentDescriptor;

/// Maximum total characters included from the parent transcript snapshot so
/// side questions stay fast and bounded even on huge sessions.
pub const MAX_PARENT_SNAPSHOT_CHARS: usize = 14_000;
/// Maximum characters retained per individual parent message in a snapshot.
pub const MAX_PARENT_MESSAGE_CHARS: usize = 1_800;
/// Maximum number of recent parent messages included in a fallback snapshot.
pub const MAX_PARENT_SNAPSHOT_MESSAGES: usize = 16;
/// Maximum number of prior side-chat turns replayed for multi-turn continuity.
pub const MAX_SIDE_HISTORY_TURNS: usize = 12;

/// Backend execution route chosen by AdeckDaemon for a side-chat turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SideChatRoute {
    /// Uses CLI-native ephemeral/diskless session fork (`claude --fork-session
    /// --no-session-persistence`, `codex exec fork --ephemeral`, `traex exec fork --ephemeral`).
    NativeEphemeralFork,
    /// Runs an isolated headless turn seeded with a bounded daemon-side parent
    /// transcript & live-runtime snapshot (used for Turn 1 / busy / non-fork CLIs).
    SnapshotFallback,
}

/// Tool/file-mutation policy for a side-chat turn.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SideChatPermissionMode {
    #[default]
    ReadOnly,
    WorkspaceWrite,
}

impl SideChatPermissionMode {
    pub fn as_canonical_permission_str(self) -> &'static str {
        match self {
            Self::ReadOnly => "readOnly",
            Self::WorkspaceWrite => "acceptEdits",
        }
    }
}

/// One prior turn inside an ephemeral side-chat thread.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SideChatHistoryTurn {
    pub role: String,
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quoted_selection: Option<String>,
}

/// Inputs used to plan a side-chat CLI invocation.
#[derive(Debug, Clone)]
pub struct SideChatPlanInput<'a> {
    pub descriptor: &'a AgentDescriptor,
    pub parent_session_id: Option<&'a str>,
    pub parent_has_settled_turn: bool,
    pub parent_is_busy: bool,
    pub parent_live_status: Option<&'a str>,
    pub workspace_path: Option<&'a str>,
    pub model: Option<&'a str>,
    pub reasoning_effort: Option<&'a str>,
    pub permission_mode: SideChatPermissionMode,
    pub question: &'a str,
    pub selected_quote: Option<&'a str>,
    pub side_history: &'a [SideChatHistoryTurn],
    pub parent_snapshot_messages: &'a [TranscriptMessage],
}

/// Concrete CLI invocation plan produced by `build_side_chat_plan`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SideChatInvocationPlan {
    pub route: SideChatRoute,
    pub canonical_agent_id: String,
    pub permission_mode: SideChatPermissionMode,
    pub cache_reuse_expected: bool,
    pub hard_read_only: bool,
    pub args: Vec<String>,
    pub command_preview: String,
}

/// Canonical normalized agent key for side-chat routing decisions.
pub fn canonical_side_chat_agent_key(agent_id: &str) -> String {
    match agent_id.trim().to_ascii_lowercase().as_str() {
        "claude" | "claude_code" | "claude-code" => "claude".to_string(),
        "codex" => "codex".to_string(),
        "traecli" | "traex" | "trae" | "trae-cli" | "trae-agent" | "traecn" => {
            "traecli".to_string()
        }
        "cursor" | "cursor_cli" | "cursor-cli" | "cursor-agent" | "agent" => "cursor".to_string(),
        "antigravity" | "agy" | "antigravity-cli" | "google-antigravity" | "googleantigravity" => {
            "antigravity".to_string()
        }
        "gemini" | "gemini-cli" => "gemini".to_string(),
        "opencode" | "open-code" => "opencode".to_string(),
        other => other.to_string(),
    }
}

/// Returns `true` when `session_id` is a synthetic UI placeholder rather than a
/// real provider session identifier persisted by the CLI.
pub fn is_synthetic_parent_session_id(session_id: &str) -> bool {
    let trimmed = session_id.trim();
    if trimmed.is_empty() {
        return true;
    }
    let lower = trimmed.to_ascii_lowercase();
    lower.starts_with("pending-")
        || lower.starts_with("pending:")
        || lower.starts_with("synthetic-")
        || lower.starts_with("ephemeral-")
        || lower.starts_with("live-")
        || lower.starts_with("term-")
        || lower.starts_with("surface-")
}

/// Returns `true` if the CLI supports true diskless/ephemeral headless forking
/// from a settled parent session ID without mutating the parent transcript.
pub fn supports_native_ephemeral_fork(canonical_agent_key: &str) -> bool {
    matches!(canonical_agent_key, "claude" | "codex" | "traecli")
}

/// Builds a bounded, human-readable text snapshot of the newest parent
/// transcript messages within `max_chars` characters.
pub fn format_bounded_parent_snapshot(
    messages: &[TranscriptMessage],
    max_messages: usize,
    max_chars: usize,
) -> String {
    if messages.is_empty() || max_messages == 0 || max_chars == 0 {
        return String::new();
    }

    let start = messages.len().saturating_sub(max_messages);
    let slice = &messages[start..];
    let mut blocks: Vec<String> = Vec::with_capacity(slice.len());
    let mut used_chars = 0usize;

    // Walk newest-to-oldest so the freshest context is always preserved under budget.
    for msg in slice.iter().rev() {
        let trimmed = msg.text.trim();
        if trimmed.is_empty() {
            continue;
        }
        let role_label = if msg.role.eq_ignore_ascii_case("user") {
            "User"
        } else {
            "Assistant"
        };
        let snippet = truncate_chars(trimmed, MAX_PARENT_MESSAGE_CHARS);
        let entry = format!("[{role_label}]\n{snippet}");
        let entry_len = entry.chars().count();
        if used_chars > 0 && used_chars.saturating_add(entry_len).saturating_add(2) > max_chars {
            break;
        }
        used_chars = used_chars.saturating_add(entry_len).saturating_add(2);
        blocks.push(entry);
    }

    blocks.reverse();
    blocks.join("\n\n")
}

/// Composes the side-chat prompt wrapper with strict non-interference
/// instructions, optional quoted excerpt, optional prior side-chat turns, and
/// (when needed) a bounded parent runtime snapshot.
pub fn build_side_chat_prompt(input: &SideChatPlanInput<'_>, route: SideChatRoute) -> String {
    let mut sections: Vec<String> = Vec::new();

    let perm_rule = match input.permission_mode {
        SideChatPermissionMode::ReadOnly => {
            "Stay strictly READ-ONLY: you may inspect files or search code to verify facts, but do NOT edit files, run mutating commands, or change workspace/git state."
        }
        SideChatPermissionMode::WorkspaceWrite => {
            "The user explicitly unlocked workspace edits for this side chat. Keep changes narrowly scoped to the side question and avoid colliding with files currently edited by the parent agent."
        }
    };

    sections.push(format!(
        "[Adeck Side Chat (/btw)]\n\
You are answering a lightweight side question attached to an ongoing parent session.\n\
Rules:\n\
- Answer ONLY the side question below concisely and directly.\n\
- Do NOT resume, continue, or complete the unfinished parent task.\n\
- Do NOT spawn subagents, background jobs, or workflows.\n\
- {perm_rule}"
    ));

    if let Some(cwd) = input.workspace_path.map(str::trim).filter(|s| !s.is_empty())
        && route == SideChatRoute::SnapshotFallback
    {
        sections.push(format!("Workspace: {cwd}"));
    }

    if route == SideChatRoute::SnapshotFallback {
        let snapshot = format_bounded_parent_snapshot(
            input.parent_snapshot_messages,
            MAX_PARENT_SNAPSHOT_MESSAGES,
            MAX_PARENT_SNAPSHOT_CHARS,
        );
        if !snapshot.is_empty() {
            sections.push(format!(
                "=== Parent Conversation Snapshot (most recent turns) ===\n{snapshot}"
            ));
        }
    }

    if input.parent_is_busy {
        if let Some(live) = input
            .parent_live_status
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            sections.push(format!(
                "=== Parent Live Runtime State ===\nThe parent agent is currently busy: {}",
                truncate_chars(live, 600)
            ));
        } else {
            sections.push(
                "=== Parent Live Runtime State ===\nThe parent agent is currently running in parallel; its in-progress turn may not yet be persisted to disk.".to_string(),
            );
        }
    }

    if !input.side_history.is_empty() {
        let start = input
            .side_history
            .len()
            .saturating_sub(MAX_SIDE_HISTORY_TURNS);
        let mut hist_lines = Vec::new();
        for turn in &input.side_history[start..] {
            let role = if turn.role.eq_ignore_ascii_case("user") {
                "User"
            } else {
                "Side Assistant"
            };
            let mut body = String::new();
            if let Some(q) = turn
                .quoted_selection
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                body.push_str(&format!("> {}\n", truncate_chars(q, 400)));
            }
            body.push_str(&truncate_chars(turn.text.trim(), 1_600));
            hist_lines.push(format!("[{role}]\n{body}"));
        }
        if !hist_lines.is_empty() {
            sections.push(format!(
                "=== Earlier Turns in This Side Chat ===\n{}",
                hist_lines.join("\n\n")
            ));
        }
    }

    if let Some(quote) = input
        .selected_quote
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        sections.push(format!(
            "=== Quoted Excerpt from Parent Conversation ===\n{}",
            truncate_chars(quote, 2_000)
        ));
    }

    sections.push(format!(
        "=== Side Question ===\n{}",
        input.question.trim()
    ));

    sections.join("\n\n")
}

/// Builds the complete CLI invocation plan (route + argv + command preview) for
/// a side-chat request according to the target agent's verified CLI contract.
pub fn build_side_chat_plan(input: &SideChatPlanInput<'_>) -> SideChatInvocationPlan {
    let key = canonical_side_chat_agent_key(&input.descriptor.id);
    let valid_parent_sid = input
        .parent_session_id
        .map(str::trim)
        .filter(|s| !is_synthetic_parent_session_id(s));

    let route = if supports_native_ephemeral_fork(&key)
        && valid_parent_sid.is_some()
        && input.parent_has_settled_turn
    {
        SideChatRoute::NativeEphemeralFork
    } else {
        SideChatRoute::SnapshotFallback
    };

    let prompt = build_side_chat_prompt(input, route);
    let (resolved_model, effort_flags) =
        resolve_model_and_effort_flags(&key, input.model, input.reasoning_effort);
    let binary_label = input
        .descriptor
        .binaries
        .first()
        .map(String::as_str)
        .unwrap_or(&input.descriptor.id);

    let (args, hard_read_only, preview_flags): (Vec<String>, bool, Vec<String>) = match key.as_str()
    {
        "claude" => {
            let perm_value = match input.permission_mode {
                SideChatPermissionMode::ReadOnly => "plan",
                SideChatPermissionMode::WorkspaceWrite => "acceptEdits",
            };
            let mut argv = vec![
                "-p".to_string(),
                "--output-format".to_string(),
                "stream-json".to_string(),
                "--verbose".to_string(),
                "--no-session-persistence".to_string(),
                "--permission-mode".to_string(),
                perm_value.to_string(),
            ];
            if route == SideChatRoute::NativeEphemeralFork
                && let Some(sid) = valid_parent_sid
            {
                argv.push("--resume".to_string());
                argv.push(sid.to_string());
                argv.push("--fork-session".to_string());
            }
            if let Some(m) = resolved_model.as_deref() {
                argv.push("--model".to_string());
                argv.push(m.to_string());
            }
            argv.extend(effort_flags);
            let preview = argv.clone();
            argv.push("--".to_string());
            argv.push(prompt);
            (argv, input.permission_mode == SideChatPermissionMode::ReadOnly, preview)
        }
        "codex" | "traecli" => {
            let sandbox_value = match input.permission_mode {
                SideChatPermissionMode::ReadOnly => "read-only",
                SideChatPermissionMode::WorkspaceWrite => "workspace-write",
            };
            let mut argv = vec![
                "exec".to_string(),
                "--sandbox".to_string(),
                sandbox_value.to_string(),
            ];
            if route == SideChatRoute::NativeEphemeralFork {
                argv.push("fork".to_string());
            }
            argv.push("--ephemeral".to_string());
            argv.push("--json".to_string());
            argv.push("--skip-git-repo-check".to_string());
            if let Some(m) = resolved_model.as_deref() {
                argv.push("--model".to_string());
                argv.push(m.to_string());
            }
            argv.extend(effort_flags);
            if route == SideChatRoute::NativeEphemeralFork
                && let Some(sid) = valid_parent_sid
            {
                argv.push(sid.to_string());
            }
            let preview = argv.clone();
            if route == SideChatRoute::SnapshotFallback {
                argv.push("--".to_string());
            }
            argv.push(prompt);
            (argv, input.permission_mode == SideChatPermissionMode::ReadOnly, preview)
        }
        "cursor" => {
            let mut argv = vec![
                "-p".to_string(),
                "--output-format".to_string(),
                "stream-json".to_string(),
                "--trust".to_string(),
            ];
            let hard_ro = input.permission_mode == SideChatPermissionMode::ReadOnly;
            if hard_ro {
                argv.push("--mode".to_string());
                argv.push("ask".to_string());
            } else {
                argv.push("--force".to_string());
                argv.push("--sandbox".to_string());
                argv.push("enabled".to_string());
            }
            if let Some(m) = resolved_model.as_deref() {
                argv.push("--model".to_string());
                argv.push(m.to_string());
            }
            argv.extend(effort_flags);
            let preview = argv.clone();
            argv.push("--".to_string());
            argv.push(prompt);
            (argv, hard_ro, preview)
        }
        _ => {
            if let Some(cli) = input.descriptor.cli.as_ref() {
                let base = if cli.coordinator_args.is_empty() {
                    cli.headless_args.as_slice()
                } else {
                    cli.coordinator_args.as_slice()
                };
                let (pre_resume_flags, mut extra_flags) = permission_mode_flags(
                    &key,
                    Some(input.permission_mode.as_canonical_permission_str()),
                    false,
                    cli,
                );
                extra_flags.extend(effort_flags);
                let mut argv = Vec::new();
                append_non_interactive_args_with_pre_resume(
                    &mut argv,
                    base,
                    &pre_resume_flags,
                    &extra_flags,
                    cli,
                    resolved_model.as_deref(),
                    None,
                    &prompt,
                );
                let preview: Vec<String> = argv
                    .iter()
                    .take(argv.len().saturating_sub(1))
                    .cloned()
                    .collect();
                (argv, false, preview)
            } else {
                (vec![prompt], false, Vec::new())
            }
        }
    };

    let command_preview = if preview_flags.is_empty() {
        format!("{binary_label} <side-prompt>")
    } else {
        format!("{binary_label} {} <side-prompt>", preview_flags.join(" "))
    };

    SideChatInvocationPlan {
        route,
        canonical_agent_id: key,
        permission_mode: input.permission_mode,
        cache_reuse_expected: route == SideChatRoute::NativeEphemeralFork,
        hard_read_only,
        args,
        command_preview,
    }
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_string();
    }
    let prefix: String = text.chars().take(max_chars.saturating_sub(1)).collect();
    format!("{prefix}…")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::drivers::AgentRegistry;

    fn sample_messages() -> Vec<TranscriptMessage> {
        vec![
            TranscriptMessage {
                id: "m1".to_string(),
                role: "user".to_string(),
                text: "Refactor daemon auth middleware".to_string(),
                turn_id: Some("t1".to_string()),
                timestamp_secs: None,
                attachments: vec![],
            },
            TranscriptMessage {
                id: "m2".to_string(),
                role: "assistant".to_string(),
                text: "Switched local UDS auth to PeerCredentialAuth.".to_string(),
                turn_id: Some("t1".to_string()),
                timestamp_secs: None,
                attachments: vec![],
            },
        ]
    }

    #[test]
    fn claude_settled_parent_uses_diskless_native_fork_plan_mode() {
        let reg = AgentRegistry::load_embedded().expect("manifest");
        let desc = reg.manifest().get("claude").expect("claude descriptor");
        let plan = build_side_chat_plan(&SideChatPlanInput {
            descriptor: desc,
            parent_session_id: Some("3a6161be-74ce-47b1-9b47-2c67187607c2"),
            parent_has_settled_turn: true,
            parent_is_busy: true,
            parent_live_status: Some("cargo test"),
            workspace_path: Some("/Users/dev/project"),
            model: Some("claude-sonnet-4-6"),
            reasoning_effort: None,
            permission_mode: SideChatPermissionMode::ReadOnly,
            question: "Why PeerCredentialAuth?",
            selected_quote: None,
            side_history: &[],
            parent_snapshot_messages: &[],
        });

        assert_eq!(plan.route, SideChatRoute::NativeEphemeralFork);
        assert!(plan.cache_reuse_expected);
        assert!(plan.hard_read_only);
        assert!(plan.args.contains(&"--fork-session".to_string()));
        assert!(plan.args.contains(&"--no-session-persistence".to_string()));
        assert!(plan.args.contains(&"--resume".to_string()));
        assert!(plan.args.contains(&"plan".to_string()));
    }

    #[test]
    fn claude_turn1_unsettled_falls_back_to_snapshot_with_messages() {
        let reg = AgentRegistry::load_embedded().expect("manifest");
        let desc = reg.manifest().get("claude").expect("claude descriptor");
        let msgs = sample_messages();
        let plan = build_side_chat_plan(&SideChatPlanInput {
            descriptor: desc,
            parent_session_id: Some("3a6161be-74ce-47b1-9b47-2c67187607c2"),
            parent_has_settled_turn: false,
            parent_is_busy: true,
            parent_live_status: Some("Running cargo test"),
            workspace_path: Some("/Users/dev/project"),
            model: None,
            reasoning_effort: None,
            permission_mode: SideChatPermissionMode::ReadOnly,
            question: "What changed so far?",
            selected_quote: Some("PeerCredentialAuth"),
            side_history: &[],
            parent_snapshot_messages: &msgs,
        });

        assert_eq!(plan.route, SideChatRoute::SnapshotFallback);
        assert!(!plan.args.contains(&"--fork-session".to_string()));
        assert!(plan.args.contains(&"--no-session-persistence".to_string()));
        let prompt = plan.args.last().expect("prompt arg");
        assert!(prompt.contains("Parent Conversation Snapshot"));
        assert!(prompt.contains("Quoted Excerpt"));
        assert!(prompt.contains("Running cargo test"));
    }

    #[test]
    fn codex_and_traecli_use_ephemeral_fork_with_sandbox_before_fork() {
        let reg = AgentRegistry::load_embedded().expect("manifest");
        for agent in ["codex", "traecli"] {
            let desc = reg.manifest().get(agent).expect("descriptor");
            let plan = build_side_chat_plan(&SideChatPlanInput {
                descriptor: desc,
                parent_session_id: Some("019c1234-5678-7000-8000-000000000001"),
                parent_has_settled_turn: true,
                parent_is_busy: false,
                parent_live_status: None,
                workspace_path: Some("/Users/dev/project"),
                model: None,
                reasoning_effort: Some("medium"),
                permission_mode: SideChatPermissionMode::ReadOnly,
                question: "Where is heartbeat timeout configured?",
                selected_quote: None,
                side_history: &[],
                parent_snapshot_messages: &[],
            });

            assert_eq!(plan.route, SideChatRoute::NativeEphemeralFork);
            assert!(plan.hard_read_only);
            let sandbox_idx = plan.args.iter().position(|a| a == "--sandbox").expect("sandbox");
            let fork_idx = plan.args.iter().position(|a| a == "fork").expect("fork");
            assert!(sandbox_idx < fork_idx, "sandbox flag must precede fork subcommand");
            assert!(plan.args.contains(&"--ephemeral".to_string()));
            assert!(plan.args.contains(&"read-only".to_string()));
        }
    }

    #[test]
    fn cursor_uses_read_only_ask_mode_and_never_resumes_parent() {
        let reg = AgentRegistry::load_embedded().expect("manifest");
        let desc = reg.manifest().get("cursor").expect("cursor");
        let msgs = sample_messages();
        let plan = build_side_chat_plan(&SideChatPlanInput {
            descriptor: desc,
            parent_session_id: Some("cursor-chat-123"),
            parent_has_settled_turn: true,
            parent_is_busy: false,
            parent_live_status: None,
            workspace_path: Some("/Users/dev/project"),
            model: None,
            reasoning_effort: None,
            permission_mode: SideChatPermissionMode::ReadOnly,
            question: "Explain this middleware",
            selected_quote: None,
            side_history: &[],
            parent_snapshot_messages: &msgs,
        });

        assert_eq!(plan.route, SideChatRoute::SnapshotFallback);
        assert!(plan.hard_read_only);
        assert!(plan.args.contains(&"ask".to_string()));
        assert!(!plan.args.contains(&"--resume".to_string()));
    }

    #[test]
    fn antigravity_uses_flag_equals_prompt_without_resuming_parent() {
        let reg = AgentRegistry::load_embedded().expect("manifest");
        let desc = reg.manifest().get("antigravity").expect("antigravity");
        let msgs = sample_messages();
        let plan = build_side_chat_plan(&SideChatPlanInput {
            descriptor: desc,
            parent_session_id: Some("agy-conv-1"),
            parent_has_settled_turn: true,
            parent_is_busy: true,
            parent_live_status: Some("Reading files"),
            workspace_path: Some("/Users/dev/project"),
            model: None,
            reasoning_effort: None,
            permission_mode: SideChatPermissionMode::ReadOnly,
            question: "Summarize the diff",
            selected_quote: None,
            side_history: &[],
            parent_snapshot_messages: &msgs,
        });

        assert_eq!(plan.route, SideChatRoute::SnapshotFallback);
        assert!(!plan.args.contains(&"--resume".to_string()));
        let last = plan.args.last().expect("prompt");
        assert!(last.starts_with("-p="));
        assert!(last.contains("Summarize the diff"));
    }

    #[test]
    fn synthetic_parent_session_ids_never_trigger_native_fork() {
        assert!(is_synthetic_parent_session_id("pending-123"));
        assert!(is_synthetic_parent_session_id("synthetic-abc"));
        assert!(is_synthetic_parent_session_id("surface-42"));
        assert!(!is_synthetic_parent_session_id("3a6161be-74ce-47b1-9b47-2c67187607c2"));
    }

    #[test]
    fn bounded_snapshot_preserves_newest_turns_under_budget() {
        let msgs: Vec<TranscriptMessage> = (0..10)
            .map(|i| TranscriptMessage {
                id: format!("m{i}"),
                role: if i % 2 == 0 { "user" } else { "assistant" }.to_string(),
                text: format!("Message {i} {}", "x".repeat(400)),
                turn_id: None,
                timestamp_secs: None,
                attachments: vec![],
            })
            .collect();
        let snap = format_bounded_parent_snapshot(&msgs, 10, 1_000);
        assert!(snap.contains("Message 9"));
        assert!(!snap.contains("Message 0"));
        assert!(snap.chars().count() <= 1_050);
    }
}
