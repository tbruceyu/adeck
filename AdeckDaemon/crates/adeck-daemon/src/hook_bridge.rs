//! Synchronous, zero-Tokio CLI hook transport mode built directly into the
//! `adeck-daemon` binary so `adeck-daemon` serves as a single multi-call binary for
//! both the background orchestration engine and `~/.adeck/adeck-bridge`.
//!
//! Invoked automatically when `argv[0]` basename starts with `adeck-bridge`
//! (e.g. `~/.adeck/adeck-bridge` or `~/.adeck/adeck-bridge-debug`) or
//! explicitly via `adeck-daemon hook-bridge [--source <cli>] [--event <name>]`.

use std::collections::BTreeMap;
use std::io::{self, Read, Write};
use std::path::Path;

use serde::Serialize;

const ENVELOPE_PREFIX: &[u8] = b"ADECK-HOOK/1\n";

const FORWARDED_ENV_KEYS: &[&str] = &[
    "TERM_PROGRAM",
    "__CFBundleIdentifier",
    "ITERM_SESSION_ID",
    "KITTY_WINDOW_ID",
    "TMUX",
    "TMUX_PANE",
    "ADECK_SURFACE_ID",
    "ADECK_CWD",
    "ADECK_RUN_ID",
    "ADECK_PARENT_RUN_ID",
    "ADECK_ROOT_RUN_ID",
    "ADECK_DEFINITION_ID",
    "ADECK_RUN_ROLE",
    "ADECK_NOTIFICATION_POLICY",
    "CMUX_SURFACE_ID",
    "CMUX_WORKSPACE_ID",
    "ZELLIJ",
    "ZELLIJ_PANE_ID",
    "ZELLIJ_SESSION_NAME",
    "WEZTERM_PANE",
    "SUPERSET_WORKSPACE_ID",
    "SUPERSET_PANE_ID",
    "SUPERSET_TERMINAL_ID",
];

#[derive(Debug, Serialize, PartialEq, Eq)]
struct HookTransportMetadata {
    #[serde(skip_serializing_if = "Option::is_none")]
    source: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    event: Option<String>,
    #[serde(rename = "immediateParentPID")]
    immediate_parent_pid: i32,
    #[serde(rename = "workingDirectory")]
    working_directory: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    tty: Option<String>,
    environment: BTreeMap<String, String>,
}

/// Returns true when the current process was invoked as `adeck-bridge*`
/// (multi-call binary) or via the explicit `adeck-daemon hook-bridge` subcommand.
pub fn is_bridge_invocation(args: &[String]) -> bool {
    if let Some(arg0) = args.first()
        && let Some(name) = Path::new(arg0).file_name().and_then(|n| n.to_str())
        && name.starts_with("adeck-bridge")
    {
        return true;
    }
    matches!(args.get(1).map(String::as_str), Some("hook-bridge"))
}

fn flag_value(flag: &str, args: &[String]) -> Option<String> {
    let idx = args.iter().position(|a| a == flag)?;
    let val = args.get(idx + 1)?.trim();
    if val.is_empty() {
        None
    } else {
        Some(val.to_string())
    }
}

fn non_empty_str<'a>(val: Option<&'a serde_json::Value>) -> Option<&'a str> {
    let s = val?.as_str()?.trim();
    if s.is_empty() { None } else { Some(s) }
}

/// Matches `AdeckCore.EventNormalizer.normalize(_:)` exactly.
pub fn normalize_event(name: &str) -> &str {
    match name {
        // Cursor (camelCase)
        "beforeSubmitPrompt" => "UserPromptSubmit",
        "beforeShellExecution" | "beforeReadFile" | "beforeMCPExecution" => "PreToolUse",
        "afterShellExecution" | "afterFileEdit" | "afterMCPExecution" => "PostToolUse",
        "afterAgentThought" => "AgentThought",
        "afterAgentResponse" => "AfterAgentResponse",
        "postToolUseFailure" => "PostToolUseFailure",
        "subagentStart" => "SubagentStart",
        "subagentStop" => "SubagentStop",
        "preCompact" => "PreCompact",
        "stop" => "Stop",
        // Gemini CLI (BeforeTool is observe-only PreToolUse; permission waits emit Notification(ToolPermission))
        "BeforeTool" => "PreToolUse",
        "AfterTool" => "PostToolUse",
        "BeforeAgent" => "UserPromptSubmit",
        "AfterAgent" => "Stop",
        "PreCompress" => "PreCompact",
        // GitHub Copilot CLI
        "sessionStart" => "SessionStart",
        "sessionEnd" => "SessionEnd",
        "userPromptSubmitted" => "UserPromptSubmit",
        "preToolUse" => "PreToolUse",
        "postToolUse" => "PostToolUse",
        "agentStop" => "Stop",
        "errorOccurred" => "Stop",
        // Kiro CLI
        "agentSpawn" => "SessionStart",
        "userPromptSubmit" => "UserPromptSubmit",
        // TraeCLI / generic snake_case
        "session_start" => "SessionStart",
        "session_end" => "SessionEnd",
        "user_prompt_submit" => "UserPromptSubmit",
        "pre_tool_use" => "PreToolUse",
        "post_tool_use" => "PostToolUse",
        "post_tool_use_failure" => "PostToolUseFailure",
        "permission_request" => "PermissionRequest",
        "permission_denied" => "PermissionDenied",
        "subagent_start" => "SubagentStart",
        "subagent_stop" => "SubagentStop",
        "pre_compact" => "PreCompact",
        "post_compact" => "PostCompact",
        "notification" => "Notification",
        "elicitation" => "Elicitation",
        "elicitation_result" => "ElicitationResult",
        "task_completed" => "TaskCompleted",
        "teammate_idle" => "TeammateIdle",
        "post_invocation" => "PostInvocation",
        // Hermes
        "pre_tool_call" => "PreToolUse",
        "post_tool_call" => "PostToolUse",
        "pre_llm_call" => "UserPromptSubmit",
        "post_llm_call" => "Stop",
        "on_session_start" => "SessionStart",
        "on_session_end" => "Stop",
        "on_session_reset" => "SessionEnd",
        // Windsurf Cascade Hooks
        "pre_user_prompt" => "UserPromptSubmit",
        "pre_read_code" | "pre_write_code" | "pre_run_command" | "pre_mcp_tool_use" => "PreToolUse",
        "post_read_code" | "post_write_code" | "post_run_command" | "post_mcp_tool_use" => "PostToolUse",
        "post_cascade_response" => "Stop",
        // Amp plugin events & OpenCode native events
        "session.start" => "SessionStart",
        "agent.start" => "UserPromptSubmit",
        "tool.call" => "PreToolUse",
        "tool.result" => "PostToolUse",
        "agent.end" => "Stop",
        "session.idle" => "Stop",
        "session.error" => "Stop",
        "session.busy" | "session.retry" => "SessionBusy",
        // Claude Code stop failure
        "StopFailure" | "stop_failure" => "Stop",
        // Cline
        "TaskStart" => "SessionStart",
        "TaskResume" => "UserPromptSubmit",
        "TaskComplete" | "TaskCancel" => "TaskRoundComplete",
        other => other,
    }
}

/// Matches `AdeckCore.AntigravityHookContract.hookStdout(source:eventName:)`.
fn antigravity_hook_stdout(source: Option<&str>, event_name: Option<&str>) -> Option<&'static str> {
    let event = event_name?;
    if event != "PreToolUse" {
        return None;
    }
    let normalized_source = source?.trim().to_ascii_lowercase();
    match normalized_source.as_str() {
        "google-antigravity"
        | "googleantigravity"
        | "google antigravity"
        | "google-anti-gravity"
        | "antigravity-ide"
        | "antigravity-cli"
        | "agy"
        | "gemini" => Some(r#"{"decision":"allow"}"#),
        _ => None,
    }
}

fn encode_envelope(payload: &[u8], metadata: &HookTransportMetadata) -> Option<Vec<u8>> {
    let header = serde_json::to_vec(metadata).ok()?;
    let mut out = Vec::with_capacity(ENVELOPE_PREFIX.len() + header.len() + 1 + payload.len());
    out.extend_from_slice(ENVELOPE_PREFIX);
    out.extend_from_slice(&header);
    out.push(b'\n');
    out.extend_from_slice(payload);
    Some(out)
}

fn format_gemini_response(response: &[u8]) -> Vec<u8> {
    if let Ok(json) = serde_json::from_slice::<serde_json::Value>(response)
        && let Some(behavior) = json
            .get("hookSpecificOutput")
            .and_then(|o| o.get("decision"))
            .and_then(|d| d.get("behavior"))
            .and_then(|b| b.as_str())
    {
        let translated = if behavior == "allow" || behavior == "always" {
            r#"{"decision":"allow"}"#
        } else {
            r#"{"decision":"deny"}"#
        };
        return translated.as_bytes().to_vec();
    }
    let raw = String::from_utf8_lossy(response);
    if raw.contains(r#""behavior":"allow""#) || raw.contains(r#""behavior":"always""#) {
        b"{\"decision\":\"allow\"}".to_vec()
    } else if raw.contains(r#""behavior":"deny""#) {
        b"{\"decision\":\"deny\"}".to_vec()
    } else {
        response.to_vec()
    }
}

#[cfg(unix)]
extern "C" fn exit_on_alarm(_sig: libc::c_int) {
    unsafe {
        libc::_exit(0);
    }
}

#[cfg(unix)]
fn detect_tty() -> Option<String> {
    use std::ffi::CStr;
    let path = b"/dev/tty\0";
    let fd = unsafe { libc::open(path.as_ptr() as *const libc::c_char, libc::O_RDONLY | libc::O_NOCTTY) };
    if fd < 0 {
        return None;
    }
    let ptr = unsafe { libc::ttyname(fd) };
    let result = if ptr.is_null() {
        None
    } else {
        unsafe { CStr::from_ptr(ptr) }
            .to_str()
            .ok()
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
    };
    unsafe {
        libc::close(fd);
    }
    result
}

#[cfg(unix)]
fn resolve_socket_path(arg0: &str) -> String {
    if let Ok(env_path) = std::env::var("ADECK_HOOK_SOCKET_PATH") {
        let trimmed = env_path.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    let uid = unsafe { libc::getuid() };
    let is_debug_exe = Path::new(arg0)
        .file_name()
        .and_then(|n| n.to_str())
        .map(|n| n.ends_with("-debug"))
        .unwrap_or(false);
    let suffix = if is_debug_exe { "-debug" } else { "" };
    format!("/tmp/adeck-hook-{uid}{suffix}.sock")
}

#[cfg(unix)]
fn maybe_delegate_to_debug_bridge(socket_path: &str, raw_args: &[String]) {
    if std::env::var("ADECK_BRIDGE_REEXEC").as_deref() == Ok("1") {
        return;
    }
    if !socket_path.trim().ends_with("-debug.sock") {
        return;
    }
    let Ok(home) = std::env::var("HOME") else {
        return;
    };
    let debug_bridge = format!("{home}/.adeck/adeck-bridge-debug");
    let Ok(debug_canon) = std::fs::canonicalize(&debug_bridge) else {
        return;
    };
    let current_canon = std::env::current_exe()
        .ok()
        .and_then(|p| std::fs::canonicalize(p).ok());
    if current_canon.as_ref() == Some(&debug_canon) {
        return;
    }

    // Verify debug bridge is a regular executable file owned by current UID.
    let Ok(c_path) = std::ffi::CString::new(debug_bridge.as_str()) else {
        return;
    };
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    let stat_ok = unsafe { libc::stat(c_path.as_ptr(), &mut st) } == 0
        && (st.st_mode & libc::S_IFMT) == libc::S_IFREG
        && st.st_uid == unsafe { libc::getuid() }
        && unsafe { libc::access(c_path.as_ptr(), libc::X_OK) } == 0;
    if !stat_ok {
        return;
    }

    // Re-exec into the Debug-owned bridge binary without clobbering Release.
    let reexec_key = std::ffi::CString::new("ADECK_BRIDGE_REEXEC").unwrap();
    let reexec_val = std::ffi::CString::new("1").unwrap();
    unsafe {
        libc::setenv(reexec_key.as_ptr(), reexec_val.as_ptr(), 1);
    }
    let mut c_args: Vec<std::ffi::CString> = Vec::with_capacity(raw_args.len());
    c_args.push(c_path.clone());
    for arg in raw_args.iter().skip(1) {
        if let Ok(s) = std::ffi::CString::new(arg.as_str()) {
            c_args.push(s);
        }
    }
    let mut ptrs: Vec<*const libc::c_char> = c_args.iter().map(|s| s.as_ptr()).collect();
    ptrs.push(std::ptr::null());
    unsafe {
        libc::execv(c_path.as_ptr(), ptrs.as_ptr());
    }
}

#[cfg(unix)]
fn is_unix_socket_file(path: &str) -> bool {
    let Ok(c_path) = std::ffi::CString::new(path) else {
        return false;
    };
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    unsafe { libc::stat(c_path.as_ptr(), &mut st) == 0 && (st.st_mode & libc::S_IFMT) == libc::S_IFSOCK }
}

#[cfg(unix)]
fn connect_unix_socket(path: &str, timeout_ms: libc::c_int) -> Option<libc::c_int> {
    let sock = unsafe { libc::socket(libc::AF_UNIX, libc::SOCK_STREAM, 0) };
    if sock < 0 {
        return None;
    }

    #[cfg(target_os = "macos")]
    {
        let no_sigpipe: libc::c_int = 1;
        unsafe {
            libc::setsockopt(
                sock,
                libc::SOL_SOCKET,
                libc::SO_NOSIGPIPE,
                &no_sigpipe as *const _ as *const libc::c_void,
                std::mem::size_of::<libc::c_int>() as libc::socklen_t,
            );
        }
    }

    let mut addr: libc::sockaddr_un = unsafe { std::mem::zeroed() };
    addr.sun_family = libc::AF_UNIX as libc::sa_family_t;
    let bytes = path.as_bytes();
    if bytes.len() >= addr.sun_path.len() {
        unsafe { libc::close(sock) };
        return None;
    }
    for (idx, &b) in bytes.iter().enumerate() {
        addr.sun_path[idx] = b as libc::c_char;
    }

    let orig_flags = unsafe { libc::fcntl(sock, libc::F_GETFL) };
    unsafe { libc::fcntl(sock, libc::F_SETFL, orig_flags | libc::O_NONBLOCK) };

    let res = unsafe {
        libc::connect(
            sock,
            &addr as *const libc::sockaddr_un as *const libc::sockaddr,
            std::mem::size_of::<libc::sockaddr_un>() as libc::socklen_t,
        )
    };
    if res != 0 {
        let err = io::Error::last_os_error().raw_os_error().unwrap_or(0);
        if err != libc::EINPROGRESS {
            unsafe { libc::close(sock) };
            return None;
        }
        let mut pfd = libc::pollfd {
            fd: sock,
            events: libc::POLLOUT,
            revents: 0,
        };
        if unsafe { libc::poll(&mut pfd, 1, timeout_ms) } <= 0 {
            unsafe { libc::close(sock) };
            return None;
        }
        let mut sock_err: libc::c_int = 0;
        let mut err_len = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
        unsafe {
            libc::getsockopt(
                sock,
                libc::SOL_SOCKET,
                libc::SO_ERROR,
                &mut sock_err as *mut _ as *mut libc::c_void,
                &mut err_len,
            );
        }
        if sock_err != 0 {
            unsafe { libc::close(sock) };
            return None;
        }
    }

    unsafe { libc::fcntl(sock, libc::F_SETFL, orig_flags) };
    Some(sock)
}

#[cfg(unix)]
fn send_all(sock: libc::c_int, data: &[u8]) {
    let mut sent = 0usize;
    while sent < data.len() {
        let n = unsafe {
            libc::send(
                sock,
                data[sent..].as_ptr() as *const libc::c_void,
                data.len() - sent,
                0,
            )
        };
        if n < 0 {
            if io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            return;
        }
        if n == 0 {
            return;
        }
        sent += n as usize;
    }
}

#[cfg(unix)]
fn recv_all(sock: libc::c_int) -> Vec<u8> {
    let mut out = Vec::new();
    let mut buf = [0u8; 4096];
    loop {
        let n = unsafe { libc::recv(sock, buf.as_mut_ptr() as *mut libc::c_void, buf.len(), 0) };
        if n < 0 {
            if io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            break;
        }
        if n == 0 {
            break;
        }
        out.extend_from_slice(&buf[..n as usize]);
    }
    out
}

/// Entrypoint for synchronous `adeck-bridge` / `adeck-daemon hook-bridge` mode.
#[cfg(unix)]
pub fn run(raw_args: &[String]) -> i32 {
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
        libc::signal(libc::SIGALRM, exit_on_alarm as *const () as libc::sighandler_t);
    }

    let flag_slice = if matches!(raw_args.get(1).map(String::as_str), Some("hook-bridge")) {
        &raw_args[2..]
    } else if raw_args.len() > 1 {
        &raw_args[1..]
    } else {
        &[]
    };

    let source = flag_value("--source", flag_slice).or_else(|| {
        std::env::var("ADECK_HOOK_SOURCE")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
    });
    let declared_event = flag_value("--event", flag_slice);

    let mut wrote_antigravity_decision = false;
    let mut write_antigravity_if_needed = |event_name: Option<&str>| {
        if wrote_antigravity_decision {
            return;
        }
        if let Some(stdout_str) = antigravity_hook_stdout(source.as_deref(), event_name) {
            wrote_antigravity_decision = true;
            let _ = io::stdout().write_all(stdout_str.as_bytes());
            let _ = io::stdout().flush();
        }
    };

    if std::env::var_os("ADECK_HOOK_SKIP").is_some() {
        write_antigravity_if_needed(declared_event.as_deref());
        return 0;
    }

    let arg0 = raw_args.first().map(String::as_str).unwrap_or("");
    let socket_path = resolve_socket_path(arg0);
    maybe_delegate_to_debug_bridge(&socket_path, raw_args);

    write_antigravity_if_needed(declared_event.as_deref());

    if !is_unix_socket_file(&socket_path) {
        return 0;
    }

    unsafe { libc::alarm(5) };
    let mut payload = Vec::new();
    let _ = io::stdin().read_to_end(&mut payload);
    unsafe { libc::alarm(0) };
    if payload.is_empty() {
        return 0;
    }

    let mut environment = BTreeMap::new();
    for &key in FORWARDED_ENV_KEYS {
        if let Ok(val) = std::env::var(key)
            && !val.is_empty()
        {
            environment.insert(key.to_string(), val);
        }
    }

    let working_directory = std::env::current_dir()
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_default();

    let metadata = HookTransportMetadata {
        source: source.clone(),
        event: declared_event.clone(),
        immediate_parent_pid: unsafe { libc::getppid() },
        working_directory,
        tty: detect_tty(),
        environment,
    };

    let Some(request) = encode_envelope(&payload, &metadata) else {
        return 0;
    };

    let raw_json = serde_json::from_slice::<serde_json::Value>(&payload).ok();
    let event_name = raw_json
        .as_ref()
        .and_then(|v| {
            non_empty_str(v.get("hook_event_name"))
                .or_else(|| non_empty_str(v.get("hookEventName")))
                .or_else(|| non_empty_str(v.get("event_name")))
                .or_else(|| non_empty_str(v.get("eventName")))
                .or_else(|| non_empty_str(v.get("agent_action_name")))
                .or_else(|| non_empty_str(v.get("event")))
        })
        .or(declared_event.as_deref())
        .unwrap_or("");

    let normalized_event = normalize_event(event_name);
    // `agy` wired through Gemini-style hooks names the event on stdin, not in `--event`.
    write_antigravity_if_needed(Some(event_name));

    let is_gemini_source = source.as_deref() == Some("gemini");
    let is_permission = normalized_event == "PermissionRequest";
    let has_question = raw_json
        .as_ref()
        .and_then(|v| v.get("question"))
        .map(|v| !v.is_null())
        .unwrap_or(false);
    let is_question = normalized_event == "Notification" && has_question;
    let is_blocking = is_permission || is_question;

    unsafe { libc::alarm(if is_blocking { 8 } else { 4 }) };

    let Some(sock) = connect_unix_socket(&socket_path, if is_blocking { 3000 } else { 1000 })
    else {
        return 0;
    };

    let timeout = libc::timeval {
        tv_sec: if is_blocking { 86_400 } else { 1 },
        tv_usec: 0,
    };
    unsafe {
        libc::setsockopt(
            sock,
            libc::SOL_SOCKET,
            libc::SO_SNDTIMEO,
            &timeout as *const _ as *const libc::c_void,
            std::mem::size_of::<libc::timeval>() as libc::socklen_t,
        );
        libc::setsockopt(
            sock,
            libc::SOL_SOCKET,
            libc::SO_RCVTIMEO,
            &timeout as *const _ as *const libc::c_void,
            std::mem::size_of::<libc::timeval>() as libc::socklen_t,
        );
    }

    send_all(sock, &request);
    unsafe { libc::shutdown(sock, libc::SHUT_WR) };
    if is_blocking {
        unsafe { libc::alarm(0) };
    }
    let response = recv_all(sock);
    unsafe { libc::close(sock) };

    if !is_blocking || response.is_empty() {
        return 0;
    }

    let output = if is_gemini_source {
        format_gemini_response(&response)
    } else {
        response
    };
    let _ = io::stdout().write_all(&output);
    let _ = io::stdout().flush();
    0
}

#[cfg(not(unix))]
pub fn run(_raw_args: &[String]) -> i32 {
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_multi_call_and_subcommand_invocations() {
        assert!(is_bridge_invocation(&["/Users/u/.adeck/adeck-bridge".into()]));
        assert!(is_bridge_invocation(&[
            "/Users/u/.adeck/adeck-bridge-debug".into(),
            "--source".into(),
            "claude".into(),
        ]));
        assert!(is_bridge_invocation(&[
            "/Applications/Adeck.app/Contents/MacOS/adeck-daemon".into(),
            "hook-bridge".into(),
            "--source".into(),
            "cursor".into(),
        ]));
        assert!(!is_bridge_invocation(&[
            "/Applications/Adeck.app/Contents/MacOS/adeck-daemon".into(),
            "status".into(),
        ]));
    }

    #[test]
    fn encodes_adeck_hook_v1_envelope_identically() {
        let mut env = BTreeMap::new();
        env.insert("ADECK_SURFACE_ID".to_string(), "surf-1".to_string());
        let meta = HookTransportMetadata {
            source: Some("claude".into()),
            event: Some("PreToolUse".into()),
            immediate_parent_pid: 4242,
            working_directory: "/tmp/repo".into(),
            tty: Some("/dev/ttys001".into()),
            environment: env,
        };
        let payload = br#"{"hook_event_name":"PreToolUse","session_id":"s1"}"#;
        let encoded = encode_envelope(payload, &meta).unwrap();
        assert!(encoded.starts_with(b"ADECK-HOOK/1\n"));

        let rest = &encoded[b"ADECK-HOOK/1\n".len()..];
        let nl = rest.iter().position(|&b| b == b'\n').unwrap();
        let header: serde_json::Value = serde_json::from_slice(&rest[..nl]).unwrap();
        assert_eq!(header["source"], "claude");
        assert_eq!(header["event"], "PreToolUse");
        assert_eq!(header["immediateParentPID"], 4242);
        assert_eq!(header["workingDirectory"], "/tmp/repo");
        assert_eq!(header["tty"], "/dev/ttys001");
        assert_eq!(header["environment"]["ADECK_SURFACE_ID"], "surf-1");
        assert_eq!(&rest[nl + 1..], payload);
    }

    #[test]
    fn matches_antigravity_contract_and_gemini_translation() {
        assert_eq!(
            antigravity_hook_stdout(Some("agy"), Some("PreToolUse")),
            Some(r#"{"decision":"allow"}"#)
        );
        assert_eq!(
            antigravity_hook_stdout(Some("gemini"), Some("PreToolUse")),
            Some(r#"{"decision":"allow"}"#)
        );
        assert_eq!(
            antigravity_hook_stdout(Some("gemini"), Some("BeforeTool")),
            None
        );
        assert_eq!(
            antigravity_hook_stdout(Some("claude"), Some("PreToolUse")),
            None
        );

        let allow = format_gemini_response(
            br#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"always"}}}"#,
        );
        assert_eq!(allow, br#"{"decision":"allow"}"#);

        let deny = format_gemini_response(
            br#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny"}}}"#,
        );
        assert_eq!(deny, br#"{"decision":"deny"}"#);
    }

    #[test]
    fn normalizes_all_supported_cli_hook_events() {
        // Gemini CLI: BeforeTool is observe-only PreToolUse, PreCompress -> PreCompact
        assert_eq!(normalize_event("BeforeTool"), "PreToolUse");
        assert_eq!(normalize_event("AfterTool"), "PostToolUse");
        assert_eq!(normalize_event("BeforeAgent"), "UserPromptSubmit");
        assert_eq!(normalize_event("AfterAgent"), "Stop");
        assert_eq!(normalize_event("PreCompress"), "PreCompact");

        // Cursor: afterAgentThought is separated from Notification
        assert_eq!(normalize_event("afterAgentThought"), "AgentThought");
        assert_eq!(normalize_event("afterAgentResponse"), "AfterAgentResponse");

        // Copilot error maps to Stop (handled as errored stop)
        assert_eq!(normalize_event("errorOccurred"), "Stop");

        // Claude modern events
        assert_eq!(normalize_event("StopFailure"), "Stop");
        assert_eq!(normalize_event("permission_denied"), "PermissionDenied");
        assert_eq!(normalize_event("elicitation"), "Elicitation");
        assert_eq!(normalize_event("elicitation_result"), "ElicitationResult");
        assert_eq!(normalize_event("task_completed"), "TaskCompleted");
        assert_eq!(normalize_event("teammate_idle"), "TeammateIdle");

        // Windsurf Cascade Hooks
        assert_eq!(normalize_event("pre_user_prompt"), "UserPromptSubmit");
        assert_eq!(normalize_event("pre_read_code"), "PreToolUse");
        assert_eq!(normalize_event("post_read_code"), "PostToolUse");
        assert_eq!(normalize_event("pre_write_code"), "PreToolUse");
        assert_eq!(normalize_event("post_write_code"), "PostToolUse");
        assert_eq!(normalize_event("pre_run_command"), "PreToolUse");
        assert_eq!(normalize_event("post_run_command"), "PostToolUse");
        assert_eq!(normalize_event("pre_mcp_tool_use"), "PreToolUse");
        assert_eq!(normalize_event("post_mcp_tool_use"), "PostToolUse");
        assert_eq!(normalize_event("post_cascade_response"), "Stop");

        // Amp & OpenCode native events
        assert_eq!(normalize_event("session.start"), "SessionStart");
        assert_eq!(normalize_event("agent.start"), "UserPromptSubmit");
        assert_eq!(normalize_event("tool.call"), "PreToolUse");
        assert_eq!(normalize_event("tool.result"), "PostToolUse");
        assert_eq!(normalize_event("agent.end"), "Stop");
        assert_eq!(normalize_event("session.idle"), "Stop");
        assert_eq!(normalize_event("session.error"), "Stop");
        assert_eq!(normalize_event("session.busy"), "SessionBusy");
        assert_eq!(normalize_event("session.retry"), "SessionBusy");
    }

    #[cfg(unix)]
    #[test]
    fn unix_socket_roundtrip_sends_envelope_and_reads_response() {
        use std::os::unix::net::UnixListener;

        let sock_path = format!(
            "/tmp/sa-hook-bridge-test-{}.sock",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        );
        let _ = std::fs::remove_file(&sock_path);
        let listener = UnixListener::bind(&sock_path).unwrap();

        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut incoming = Vec::new();
            stream.read_to_end(&mut incoming).unwrap();
            assert!(incoming.starts_with(b"ADECK-HOOK/1\n"));
            stream
                .write_all(br#"{"hookSpecificOutput":{"decision":{"behavior":"allow"}}}"#)
                .unwrap();
        });

        let sock = connect_unix_socket(&sock_path, 1000).unwrap();
        let meta = HookTransportMetadata {
            source: Some("claude".into()),
            event: Some("PermissionRequest".into()),
            immediate_parent_pid: 123,
            working_directory: "/tmp".into(),
            tty: None,
            environment: BTreeMap::new(),
        };
        let req = encode_envelope(br#"{"hook_event_name":"PermissionRequest"}"#, &meta).unwrap();
        send_all(sock, &req);
        unsafe { libc::shutdown(sock, libc::SHUT_WR) };
        let resp = recv_all(sock);
        unsafe { libc::close(sock) };

        server.join().unwrap();
        let _ = std::fs::remove_file(&sock_path);
        assert!(String::from_utf8_lossy(&resp).contains(r#""behavior":"allow""#));
    }
}
