use std::collections::{HashMap, HashSet};
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::drivers::AgentRegistry;
use crate::transcript_signals::normalize_permission_mode;

/// Extracted repeatable launch flags and agent identity from a live process or shell command.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ExtractedAgentInvocation {
    pub agent_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub executable_override: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id_from_argv: Option<String>,
    #[serde(default)]
    pub resumes_latest_session: bool,
    #[serde(default)]
    pub safe_arguments: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
}

struct FlagSpec {
    boolean_flags: &'static [&'static str],
    value_flags: &'static [&'static str],
    config_kv_flags: &'static [&'static str],
}

const RUNTIME_WRAPPERS: &[&str] = &[
    "node", "bun", "deno", "python", "python3", "env", "npx", "bunx", "pnpx",
];

const SECRET_CONFIG_KEYWORDS: &[&str] = &[
    "token", "key", "secret", "password", "passwd", "auth", "cookie", "bearer",
];

const BOOLEAN_PERMISSION_FLAGS: &[&str] = &[
    "--dangerously-skip-permissions",
    "--dangerously-bypass-approvals-and-sandbox",
    "--full-auto",
    "--yolo",
    "--force",
    "-f",
];

const VALUE_PERMISSION_FLAGS: &[&str] = &[
    "--permission-mode",
    "--sandbox",
    "-s",
    "--ask-for-approval",
    "-a",
    "--approval-mode",
    "--permissions",
    "--mode",
];

const REPEATABLE_VALUE_FLAGS: &[&str] = &["--add-dir", "-c", "--config"];

fn flag_spec_for_agent(agent_id: &str) -> FlagSpec {
    match agent_id {
        "claude" => FlagSpec {
            boolean_flags: &[
                "--dangerously-skip-permissions",
                "--allow-dangerously-skip-permissions",
                "--verbose",
                "--chrome",
                "--no-chrome",
            ],
            value_flags: &[
                "--permission-mode",
                "--model",
                "-m",
                "--effort",
                "--add-dir",
                "--agent",
            ],
            config_kv_flags: &[],
        },
        "codex" => FlagSpec {
            boolean_flags: &[
                "--dangerously-bypass-approvals-and-sandbox",
                "--full-auto",
                "--yolo",
                "--search",
            ],
            value_flags: &[
                "--sandbox",
                "-s",
                "--ask-for-approval",
                "-a",
                "--model",
                "-m",
                "--profile",
                "-p",
                "--cd",
                "-C",
                "--add-dir",
            ],
            config_kv_flags: &["-c", "--config"],
        },
        "cursor" => FlagSpec {
            boolean_flags: &["--force", "-f", "--yolo", "--trust", "--approve-mcps"],
            value_flags: &["--sandbox", "--model", "-m", "--mode", "--workspace"],
            config_kv_flags: &[],
        },
        "opencode" => FlagSpec {
            boolean_flags: &[],
            value_flags: &["--model", "-m", "--agent"],
            config_kv_flags: &[],
        },
        "gemini" => FlagSpec {
            boolean_flags: &["--yolo", "-y", "--sandbox", "-s"],
            value_flags: &["--approval-mode", "--model", "-m"],
            config_kv_flags: &[],
        },
        "agy" => FlagSpec {
            boolean_flags: &[
                "--dangerously-skip-permissions",
                "--sandbox",
                "--remote-agent",
                "--remote-control",
            ],
            value_flags: &[
                "--model",
                "--effort",
                "--mode",
                "--agent",
                "--add-dir",
                "--project",
            ],
            config_kv_flags: &[],
        },
        "traecli" => FlagSpec {
            boolean_flags: &[
                "--dangerously-bypass-approvals-and-sandbox",
                "--dangerously-bypass-hook-trust",
                "--full-auto",
                "--yolo",
            ],
            value_flags: &["--model", "-m", "--permissions", "--cd", "-C"],
            config_kv_flags: &["-c", "--config"],
        },
        "pi" => FlagSpec {
            boolean_flags: &["--yolo"],
            value_flags: &["--model", "-m", "--provider"],
            config_kv_flags: &[],
        },
        "kimi" => FlagSpec {
            boolean_flags: &["--yolo"],
            value_flags: &["--model", "-m", "--agent"],
            config_kv_flags: &[],
        },
        "kiro" => FlagSpec {
            boolean_flags: &["--trust-all-tools"],
            value_flags: &["--model", "-m", "--agent"],
            config_kv_flags: &[],
        },
        "copilot" => FlagSpec {
            boolean_flags: &["--allow-all-tools", "--yolo"],
            value_flags: &["--model", "-m", "--agent"],
            config_kv_flags: &[],
        },
        _ => FlagSpec {
            boolean_flags: &[],
            value_flags: &[],
            config_kv_flags: &[],
        },
    }
}

pub fn extract_from_shell_command(command: &str) -> Option<ExtractedAgentInvocation> {
    let segments = split_shell_command_segments(command);
    for segment in segments.into_iter().rev() {
        let tokens = strip_leading_env_assignments(&segment);
        if tokens.is_empty() {
            continue;
        }
        if let Some(extracted) = extract_from_argv(None, &tokens) {
            return Some(extracted);
        }
    }
    None
}

pub fn extract_from_argv(
    executable_path: Option<&str>,
    arguments: &[String],
) -> Option<ExtractedAgentInvocation> {
    let (agent_id, executable_override, arg_start_index) =
        identify_agent(executable_path, arguments)?;
    let tail = if arg_start_index < arguments.len() {
        &arguments[arg_start_index..]
    } else {
        &[]
    };
    let spec = flag_spec_for_agent(&agent_id);

    let mut safe_args = Vec::new();
    let mut session_id_from_argv: Option<String> = None;
    let mut resumes_latest_session = false;
    let mut permission_mode: Option<String> = None;

    let mut index = 0;
    while index < tail.len() {
        let token = &tail[index];
        if token == "--" {
            break;
        }

        if let Some(captured) = capture_resume_directive(tail, &mut index, &agent_id) {
            match captured {
                CapturedResumeDirective::SessionId(id) => {
                    if session_id_from_argv.is_none() {
                        session_id_from_argv = Some(id);
                    }
                }
                CapturedResumeDirective::LatestSession => {
                    resumes_latest_session = true;
                }
                CapturedResumeDirective::Ignored => {}
            }
            continue;
        }

        if is_one_shot_prompt_flag(token, &agent_id) {
            index += 1;
            if index < tail.len() && !tail[index].starts_with('-') {
                index += 1;
            }
            continue;
        }

        if token.starts_with('-')
            && let Some(eq) = token.find('=')
        {
            let flag = &token[..eq];
            let value = &token[eq + 1..];
            if spec.value_flags.contains(&flag) {
                if is_safe_token(value) {
                    safe_args.push(flag.to_string());
                    safe_args.push(value.to_string());
                    if let Some(inferred) = infer_permission_mode(flag, Some(value)) {
                        permission_mode = Some(inferred);
                    }
                }
            } else if spec.config_kv_flags.contains(&flag) && is_safe_config_assignment(value) {
                safe_args.push(flag.to_string());
                safe_args.push(value.to_string());
            }
            index += 1;
            continue;
        }

        if spec.boolean_flags.contains(&token.as_str()) {
            safe_args.push(token.clone());
            if let Some(inferred) = infer_permission_mode(token, None) {
                permission_mode = Some(inferred);
            }
            index += 1;
            continue;
        }

        if spec.value_flags.contains(&token.as_str()) {
            if index + 1 < tail.len() {
                let value = &tail[index + 1];
                if is_safe_token(value) {
                    safe_args.push(token.clone());
                    safe_args.push(value.clone());
                    if let Some(inferred) = infer_permission_mode(token, Some(value)) {
                        permission_mode = Some(inferred);
                    }
                }
                index += 2;
            } else {
                index += 1;
            }
            continue;
        }

        if spec.config_kv_flags.contains(&token.as_str()) {
            if index + 1 < tail.len() {
                let value = &tail[index + 1];
                if is_safe_config_assignment(value) {
                    safe_args.push(token.clone());
                    safe_args.push(value.clone());
                }
                index += 2;
            } else {
                index += 1;
            }
            continue;
        }

        index += 1;
    }

    Some(ExtractedAgentInvocation {
        agent_id,
        executable_override,
        session_id_from_argv,
        resumes_latest_session,
        safe_arguments: deduplicate_arguments(&safe_args),
        permission_mode,
    })
}

pub fn merging_permission_mode(
    raw_permission_mode: Option<&str>,
    agent_id: &str,
    arguments: &[String],
    override_existing: bool,
    registry: &AgentRegistry,
) -> Vec<String> {
    let normalized = deduplicate_arguments(arguments);
    let Some(mode) = normalize_permission_mode(raw_permission_mode) else {
        return normalized;
    };
    let canonical = registry.canonical_desktop_id(agent_id);

    if override_existing {
        let applied = apply_runtime_permission_mode(&mode, &canonical, &normalized);
        return deduplicate_arguments(&applied);
    }

    let has_perm_flag = normalized.iter().any(|arg| {
        BOOLEAN_PERMISSION_FLAGS.contains(&arg.as_str())
            || VALUE_PERMISSION_FLAGS.contains(&arg.as_str())
    });
    if has_perm_flag {
        return normalized;
    }

    let mut combined = normalized;
    combined.extend(permission_flags(&mode, &canonical));
    deduplicate_arguments(&combined)
}

fn apply_runtime_permission_mode(mode: &str, canonical: &str, arguments: &[String]) -> Vec<String> {
    // In Agy, `--dangerously-skip-permissions` is orthogonal to `--mode`.
    if canonical == "agy" {
        return match mode {
            "fullAccess" => {
                if arguments.iter().any(|a| a == "--dangerously-skip-permissions") {
                    arguments.to_vec()
                } else {
                    let mut out = arguments.to_vec();
                    out.push("--dangerously-skip-permissions".to_string());
                    out
                }
            }
            "acceptEdits" => {
                let mut out = strip_flags(&[], &["--mode"], arguments);
                out.push("--mode".to_string());
                out.push("accept-edits".to_string());
                out
            }
            "plan" => {
                let mut out = strip_flags(&[], &["--mode"], arguments);
                out.push("--mode".to_string());
                out.push("plan".to_string());
                out
            }
            _ => strip_flags(&[], &["--mode"], arguments),
        };
    }

    if inferred_permission_mode_from_args(arguments).as_deref() == Some(mode) {
        return arguments.to_vec();
    }

    let mut stripped = strip_flags(BOOLEAN_PERMISSION_FLAGS, VALUE_PERMISSION_FLAGS, arguments);
    stripped.extend(permission_flags(mode, canonical));
    stripped
}

fn permission_flags(mode: &str, canonical: &str) -> Vec<String> {
    let to_vec = |items: &[&str]| items.iter().map(|s| (*s).to_string()).collect();
    match canonical {
        "claude" => match mode {
            "fullAccess" => to_vec(&["--dangerously-skip-permissions"]),
            "acceptEdits" => to_vec(&["--permission-mode", "acceptEdits"]),
            "plan" => to_vec(&["--permission-mode", "plan"]),
            _ => Vec::new(),
        },
        "codex" => match mode {
            "fullAccess" => to_vec(&["--dangerously-bypass-approvals-and-sandbox"]),
            "acceptEdits" => to_vec(&["--full-auto"]),
            "readOnly" => to_vec(&["--sandbox", "read-only"]),
            _ => Vec::new(),
        },
        "cursor" | "gemini" => {
            if mode == "fullAccess" {
                to_vec(&["--yolo"])
            } else {
                Vec::new()
            }
        }
        "agy" => match mode {
            "fullAccess" => to_vec(&["--dangerously-skip-permissions"]),
            "acceptEdits" => to_vec(&["--mode", "accept-edits"]),
            "plan" => to_vec(&["--mode", "plan"]),
            _ => Vec::new(),
        },
        "traecli" => match mode {
            "acceptEdits" => to_vec(&["--permissions", "auto"]),
            "fullAccess" => to_vec(&["--permissions", "full-access"]),
            "readOnly" => to_vec(&["--permissions", "read-only"]),
            _ => Vec::new(),
        },
        _ => Vec::new(),
    }
}

fn inferred_permission_mode_from_args(arguments: &[String]) -> Option<String> {
    let mut inferred: Option<String> = None;
    let mut i = 0;
    while i < arguments.len() {
        let token = arguments[i].as_str();
        if VALUE_PERMISSION_FLAGS.contains(&token) {
            let value = arguments.get(i + 1).map(String::as_str);
            if let Some(mode) = infer_permission_mode(token, value) {
                inferred = Some(mode);
            }
            i += if value.is_some() { 2 } else { 1 };
        } else if BOOLEAN_PERMISSION_FLAGS.contains(&token) {
            if let Some(mode) = infer_permission_mode(token, None) {
                inferred = Some(mode);
            }
            i += 1;
        } else {
            i += 1;
        }
    }
    inferred
}

fn strip_flags(boolean: &[&str], value: &[&str], arguments: &[String]) -> Vec<String> {
    let mut result = Vec::new();
    let mut i = 0;
    while i < arguments.len() {
        let token = arguments[i].as_str();
        if boolean.contains(&token) {
            i += 1;
            continue;
        }
        if value.contains(&token) {
            i += if i + 1 < arguments.len() && !arguments[i + 1].starts_with('-') {
                2
            } else {
                1
            };
            continue;
        }
        result.push(arguments[i].clone());
        i += 1;
    }
    result
}

pub fn deduplicate_arguments(args: &[String]) -> Vec<String> {
    enum Entry<'a> {
        Pair(&'a str, &'a str),
        Single(&'a str),
    }

    let mut entries = Vec::new();
    let mut i = 0;
    while i < args.len() {
        let token = args[i].as_str();
        if i + 1 < args.len() && !args[i + 1].starts_with('-') && token.starts_with('-') {
            entries.push(Entry::Pair(token, args[i + 1].as_str()));
            i += 2;
        } else {
            entries.push(Entry::Single(token));
            i += 1;
        }
    }

    let mut last_idx_by_single_flag: HashMap<&str, usize> = HashMap::new();
    for (idx, entry) in entries.iter().enumerate() {
        if let Entry::Pair(flag, _) = entry
            && !REPEATABLE_VALUE_FLAGS.contains(flag)
        {
            last_idx_by_single_flag.insert(flag, idx);
        }
    }

    let mut result = Vec::new();
    let mut seen_booleans = HashSet::new();
    let mut seen_repeatable = HashSet::new();

    for (idx, entry) in entries.iter().enumerate() {
        match entry {
            Entry::Pair(flag, val) => {
                if REPEATABLE_VALUE_FLAGS.contains(flag) {
                    let key = format!("{flag}\0{val}");
                    if seen_repeatable.insert(key) {
                        result.push((*flag).to_string());
                        result.push((*val).to_string());
                    }
                } else if last_idx_by_single_flag.get(flag) == Some(&idx) {
                    result.push((*flag).to_string());
                    result.push((*val).to_string());
                }
            }
            Entry::Single(token) => {
                if seen_booleans.insert(*token) {
                    result.push((*token).to_string());
                }
            }
        }
    }
    result
}

fn identify_agent(
    executable_path: Option<&str>,
    arguments: &[String],
) -> Option<(String, Option<String>, usize)> {
    let exe_base = executable_path
        .and_then(|p| Path::new(p).file_name())
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_lowercase();
    let arg0_base = arguments
        .first()
        .and_then(|p| Path::new(p).file_name())
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_lowercase();

    if let Some(direct) = match_agent_token(
        &arg0_base,
        arguments.first().map(String::as_str).or(executable_path),
    ) {
        let ov = safe_executable_override(&arg0_base, &direct);
        return Some((direct, ov, 1));
    }
    if !RUNTIME_WRAPPERS.contains(&exe_base.as_str())
        && let Some(direct) = match_agent_token(&exe_base, executable_path)
    {
        let ov = safe_executable_override(&exe_base, &direct);
        return Some((direct, ov, 1));
    }

    if RUNTIME_WRAPPERS.contains(&exe_base.as_str()) || RUNTIME_WRAPPERS.contains(&arg0_base.as_str())
    {
        let mut idx = 1;
        while idx < arguments.len() {
            let candidate = &arguments[idx];
            if candidate.starts_with('-') {
                idx += 1;
                continue;
            }
            let base = strip_script_extension(
                &Path::new(candidate)
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("")
                    .to_lowercase(),
            );
            if let Some(matched) = match_agent_token(&base, Some(candidate)) {
                let ov = safe_executable_override(&base, &matched);
                return Some((matched, ov, idx + 1));
            }
            if let Some(path_matched) = match_agent_from_script_path(candidate) {
                return Some((path_matched, None, idx + 1));
            }
            break;
        }
    }
    None
}

fn strip_script_extension(name: &str) -> String {
    for ext in [".mjs", ".cjs", ".js", ".ts", ".py", ".sh"] {
        if let Some(stripped) = name.strip_suffix(ext) {
            return stripped.to_string();
        }
    }
    name.to_string()
}

fn match_agent_token(token: &str, full_path: Option<&str>) -> Option<String> {
    if token.is_empty() {
        return None;
    }
    let matched = match token {
        "claude" | "claude-code" => "claude",
        "codex" => "codex",
        "cursor-agent" => "cursor",
        "agent" => {
            let lower_path = full_path.unwrap_or("").to_lowercase();
            if lower_path.contains("cursor")
                || lower_path.contains("/.local/bin/agent")
                || lower_path.contains("/homebrew/bin/agent")
                || lower_path.contains("/usr/local/bin/agent")
                || full_path == Some("agent")
            {
                "cursor"
            } else {
                return None;
            }
        }
        "opencode" => "opencode",
        "gemini" => "gemini",
        "agy" | "antigravity-cli" => "agy",
        "trae" | "traecli" | "trae-cli" | "traex" | "trae-agent" => "traecli",
        "pi" => "pi",
        "kimi" | "kimi-cli" => "kimi",
        "kiro" | "kiro-cli" => "kiro",
        "copilot" | "github-copilot-cli" => "copilot",
        _ => return None,
    };
    Some(matched.to_string())
}

fn match_agent_from_script_path(path: &str) -> Option<String> {
    let lower = path.to_lowercase();
    if lower.contains("claude-code") || lower.contains("/@anthropic-ai/claude") {
        return Some("claude".to_string());
    }
    if lower.contains("/@openai/codex") || lower.contains("/codex/") {
        return Some("codex".to_string());
    }
    if lower.contains("cursor-agent") || lower.contains("/cursor/") {
        return Some("cursor".to_string());
    }
    if lower.contains("/opencode/") || lower.contains("opencode-ai") {
        return Some("opencode".to_string());
    }
    if lower.contains("gemini-cli") || lower.contains("/@google/gemini") {
        return Some("gemini".to_string());
    }
    if lower.contains("antigravity-cli") || lower.contains("google-antigravity") {
        return Some("agy".to_string());
    }
    if lower.contains("traecli") || lower.contains("traex") {
        return Some("traecli".to_string());
    }
    None
}

fn safe_executable_override(base: &str, agent_id: &str) -> Option<String> {
    if base.is_empty() || !is_safe_token(base) {
        return None;
    }
    match (agent_id, base) {
        ("cursor", "cursor-agent")
        | ("cursor", "agent")
        | ("traecli", "traecli")
        | ("traecli", "trae")
        | ("traecli", "traex")
        | ("kimi", "kimi-cli")
        | ("kiro", "kiro-cli")
        | ("copilot", "github-copilot-cli") => Some(base.to_string()),
        _ => None,
    }
}

enum CapturedResumeDirective {
    SessionId(String),
    LatestSession,
    Ignored,
}

fn capture_resume_directive(
    args: &[String],
    index: &mut usize,
    agent_id: &str,
) -> Option<CapturedResumeDirective> {
    let token = &args[*index];
    let lower = token.to_lowercase();

    for prefix in [
        "--resume=",
        "--session=",
        "--session-id=",
        "--conversation=",
        "--thread=",
    ] {
        if lower.starts_with(prefix) {
            let value = &token[prefix.len()..];
            *index += 1;
            if value.eq_ignore_ascii_case("latest") || value.eq_ignore_ascii_case("last") {
                return Some(CapturedResumeDirective::LatestSession);
            }
            return if is_safe_token(value) && !value.is_empty() {
                Some(CapturedResumeDirective::SessionId(value.to_string()))
            } else {
                Some(CapturedResumeDirective::Ignored)
            };
        }
    }

    let is_resume_value_flag = matches!(
        lower.as_str(),
        "--resume" | "-r" | "--conversation" | "--session" | "--session-id" | "resume" | "fork" | "--fork"
    ) || (lower == "-s" && agent_id == "opencode");

    if is_resume_value_flag {
        *index += 1;
        if *index < args.len() {
            let next = &args[*index];
            let next_lower = next.to_lowercase();
            if matches!(next_lower.as_str(), "--last" | "latest" | "last") {
                *index += 1;
                return Some(CapturedResumeDirective::LatestSession);
            }
            if !next.starts_with('-') && is_safe_token(next) && !next.is_empty() {
                *index += 1;
                return Some(CapturedResumeDirective::SessionId(next.clone()));
            }
        }
        if matches!(lower.as_str(), "--resume" | "-r" | "resume") {
            return Some(CapturedResumeDirective::LatestSession);
        }
        return Some(CapturedResumeDirective::Ignored);
    }

    if lower == "--continue" || lower == "--last" {
        *index += 1;
        return Some(CapturedResumeDirective::LatestSession);
    }

    if lower == "-c" && agent_id != "codex" && agent_id != "traecli" {
        *index += 1;
        return Some(CapturedResumeDirective::LatestSession);
    }

    if lower == "--fork-session" {
        *index += 1;
        return Some(CapturedResumeDirective::Ignored);
    }

    None
}

fn is_one_shot_prompt_flag(token: &str, agent_id: &str) -> bool {
    token == "--print" || token == "--prompt" || (token == "-p" && agent_id != "codex")
}

fn infer_permission_mode(flag: &str, value: Option<&str>) -> Option<String> {
    match flag {
        "--dangerously-skip-permissions"
        | "--dangerously-bypass-approvals-and-sandbox"
        | "--yolo"
        | "--force"
        | "-f" => Some("fullAccess".to_string()),
        "--full-auto" => Some("acceptEdits".to_string()),
        "--permission-mode"
        | "--approval-mode"
        | "--permissions"
        | "--mode"
        | "--sandbox"
        | "-s" => normalize_permission_mode(value),
        _ => None,
    }
}

fn is_safe_token(token: &str) -> bool {
    !token.is_empty() && !token.chars().any(|c| c.is_control())
}

fn is_safe_config_assignment(value: &str) -> bool {
    if !is_safe_token(value) {
        return false;
    }
    let Some(eq) = value.find('=') else {
        return false;
    };
    let key = value[..eq].to_lowercase();
    !SECRET_CONFIG_KEYWORDS.iter().any(|kw| key.contains(kw))
}

fn split_shell_command_segments(command: &str) -> Vec<Vec<String>> {
    let mut segments = Vec::new();
    let mut current_segment = Vec::new();
    let mut current_token = String::new();
    let mut has_token = false;
    let mut in_single_quote = false;
    let mut in_double_quote = false;
    let mut escaped = false;

    let chars: Vec<char> = command.chars().collect();
    let mut i = 0;

    let flush_token = |token: &mut String, has: &mut bool, seg: &mut Vec<String>| {
        if *has {
            seg.push(std::mem::take(token));
            *has = false;
        }
    };

    while i < chars.len() {
        let ch = chars[i];
        if escaped {
            current_token.push(ch);
            has_token = true;
            escaped = false;
            i += 1;
            continue;
        }
        if in_single_quote {
            if ch == '\'' {
                in_single_quote = false;
            } else {
                current_token.push(ch);
                has_token = true;
            }
            i += 1;
            continue;
        }
        if in_double_quote {
            if ch == '"' {
                in_double_quote = false;
            } else if ch == '\\' {
                escaped = true;
            } else {
                current_token.push(ch);
                has_token = true;
            }
            i += 1;
            continue;
        }

        match ch {
            '\\' => {
                escaped = true;
                i += 1;
            }
            '\'' => {
                in_single_quote = true;
                has_token = true;
                i += 1;
            }
            '"' => {
                in_double_quote = true;
                has_token = true;
                i += 1;
            }
            ';' | '\n' => {
                flush_token(&mut current_token, &mut has_token, &mut current_segment);
                if !current_segment.is_empty() {
                    segments.push(std::mem::take(&mut current_segment));
                }
                i += 1;
            }
            '&' | '|' => {
                flush_token(&mut current_token, &mut has_token, &mut current_segment);
                if !current_segment.is_empty() {
                    segments.push(std::mem::take(&mut current_segment));
                }
                if i + 1 < chars.len() && chars[i + 1] == ch {
                    i += 2;
                } else {
                    i += 1;
                }
            }
            _ => {
                if ch.is_whitespace() {
                    flush_token(&mut current_token, &mut has_token, &mut current_segment);
                } else {
                    current_token.push(ch);
                    has_token = true;
                }
                i += 1;
            }
        }
    }

    flush_token(&mut current_token, &mut has_token, &mut current_segment);
    if !current_segment.is_empty() {
        segments.push(current_segment);
    }
    segments
}

fn strip_leading_env_assignments(tokens: &[String]) -> Vec<String> {
    let mut index = 0;
    while index < tokens.len() {
        let token = tokens[index].as_str();
        if is_shell_env_assignment(token) {
            index += 1;
            continue;
        }
        if matches!(token, "env" | "command" | "exec") {
            index += 1;
            while index < tokens.len() {
                let next = tokens[index].as_str();
                if next == "--" {
                    index += 1;
                    break;
                }
                if next.starts_with('-') || is_shell_env_assignment(next) {
                    index += 1;
                    continue;
                }
                break;
            }
            continue;
        }
        break;
    }
    tokens[index..].to_vec()
}

fn is_shell_env_assignment(token: &str) -> bool {
    let Some(eq) = token.find('=') else {
        return false;
    };
    if eq == 0 {
        return false;
    }
    let name = &token[..eq];
    let mut chars = name.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    if !first.is_alphabetic() && first != '_' {
        return false;
    }
    chars.all(|c| c.is_alphanumeric() || c == '_')
}
