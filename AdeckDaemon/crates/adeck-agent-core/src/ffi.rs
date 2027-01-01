use std::ffi::{CStr, CString, c_char};
use std::path::Path;
use std::ptr;
use std::sync::OnceLock;

use crate::cursor_store;
use crate::diffs;
use crate::driver::StreamDecoder;
use crate::drivers::AgentRegistry;
use crate::launch_flags;
use crate::subagents;
use crate::tools;
use crate::transcript_paths;
use crate::transcript_signals;

fn global_registry() -> &'static AgentRegistry {
    static REG: OnceLock<AgentRegistry> = OnceLock::new();
    REG.get_or_init(|| {
        AgentRegistry::load_embedded().expect("embedded agent-manifest.json must be valid")
    })
}

fn str_from_c<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().ok()
}

fn c_string_ptr(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(cs) => cs.into_raw(),
        Err(err) => {
            // Strip any embedded NUL bytes as a safety fallback.
            let cleaned: Vec<u8> = err.into_vec().into_iter().filter(|&b| b != 0).collect();
            CString::new(cleaned)
                .map(CString::into_raw)
                .unwrap_or(ptr::null_mut())
        }
    }
}

fn json_c_string_ptr<T: serde::Serialize>(val: &T) -> *mut c_char {
    match serde_json::to_string(val) {
        Ok(json) => c_string_ptr(json),
        Err(_) => ptr::null_mut(),
    }
}

/// Frees any UTF-8 C string returned by `adeck_agent_core_*` functions.
///
/// # Safety
/// `ptr` must either be null or a pointer previously returned by this library
/// and not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_agent_core_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        // SAFETY: Caller guarantees `ptr` came from `CString::into_raw` in this library.
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

/// Returns the desktop-compatible `{"agents": [...]}` manifest JSON derived from
/// the single canonical `agent-manifest.json`. Caller frees with `adeck_agent_core_string_free`.
#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_desktop_manifest_json() -> *mut c_char {
    c_string_ptr(global_registry().manifest().export_desktop_manifest_json())
}

/// Normalizes any agent ID / CLI binary / alias into the canonical desktop agent ID
/// (e.g. `"google-antigravity"` -> `"agy"`, `"cursor-agent"` -> `"cursor"`).
#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_canonical_desktop_id(raw_id: *const c_char) -> *mut c_char {
    let Some(raw) = str_from_c(raw_id) else {
        return ptr::null_mut();
    };
    c_string_ptr(global_registry().canonical_desktop_id(raw))
}

/// Returns JSON-encoded `DriverCapabilities` for an agent ID or alias, or NULL if unknown.
#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_driver_capabilities_json(
    id_or_alias: *const c_char,
) -> *mut c_char {
    let Some(id) = str_from_c(id_or_alias) else {
        return ptr::null_mut();
    };
    let Some(driver) = global_registry().driver(id) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&driver.capabilities())
}

/// Parses aggregate `TokenUsage` JSON from an on-disk transcript path (`jsonl`, `json`, or `db#session_id`).
/// Returns NULL when no usage data is found.
#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_token_usage_json(
    agent_id: *const c_char,
    path: *const c_char,
) -> *mut c_char {
    let (Some(agent_id), Some(path)) = (str_from_c(agent_id), str_from_c(path)) else {
        return ptr::null_mut();
    };
    let Some(usage) = global_registry().parse_token_usage(agent_id, Path::new(path)) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&usage)
}

/// Parses timestamped `Vec<UsageTurn>` JSON array from an on-disk transcript path.
#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_token_usage_turns_json(
    agent_id: *const c_char,
    path: *const c_char,
    fallback_epoch_secs: f64,
) -> *mut c_char {
    let (Some(agent_id), Some(path)) = (str_from_c(agent_id), str_from_c(path)) else {
        return ptr::null_mut();
    };
    let turns =
        global_registry().parse_token_usage_turns(agent_id, Path::new(path), fallback_epoch_secs);
    json_c_string_ptr(&turns)
}

/// Parses canonical `TranscriptDocument` JSON from an on-disk transcript path.
/// Returns NULL if the agent has no transcript parser or the file cannot be read.
#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_transcript_json(
    agent_id: *const c_char,
    path: *const c_char,
) -> *mut c_char {
    let (Some(agent_id), Some(path)) = (str_from_c(agent_id), str_from_c(path)) else {
        return ptr::null_mut();
    };
    let Some(doc) = global_registry().parse_transcript(agent_id, Path::new(path)) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&doc)
}

// MARK: - Tool Use & Code Diff Parsers

/// Parses `Vec<ToolUseRecord>` JSON array from an on-disk transcript path for any supported agent.
#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_tool_uses_json(
    agent_id: *const c_char,
    path: *const c_char,
) -> *mut c_char {
    let (Some(agent_id), Some(path)) = (str_from_c(agent_id), str_from_c(path)) else {
        return ptr::null_mut();
    };
    let canonical = global_registry().canonical_desktop_id(agent_id);
    let records = tools::parse_tool_uses(&canonical, Path::new(path));
    json_c_string_ptr(&records)
}

/// Parses `Vec<CodeDiffRecord>` JSON array from an on-disk transcript path for any supported agent.
#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_code_diffs_json(
    agent_id: *const c_char,
    path: *const c_char,
) -> *mut c_char {
    let (Some(agent_id), Some(path)) = (str_from_c(agent_id), str_from_c(path)) else {
        return ptr::null_mut();
    };
    let canonical = global_registry().canonical_desktop_id(agent_id);
    let records = diffs::parse_diffs(&canonical, Path::new(path));
    json_c_string_ptr(&records)
}

/// Parses a Codex/TraeCli `apply_patch` payload into `Vec<CodeDiffRecord>` JSON.
#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_codex_apply_patch_json(
    patch_text: *const c_char,
) -> *mut c_char {
    let Some(text) = str_from_c(patch_text) else {
        return ptr::null_mut();
    };
    let records = diffs::parse_codex_apply_patch(text, "patch", "apply_patch", None, None);
    json_c_string_ptr(&records)
}

/// Computes a unified diff for `path` between `old_text` and `new_text` with `context_lines`.
/// Returns NULL when `old_text` and `new_text` have identical lines.
#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_unified_diff(
    path: *const c_char,
    old_text: *const c_char,
    new_text: *const c_char,
    context_lines: usize,
) -> *mut c_char {
    let (Some(path), Some(old), Some(new)) = (
        str_from_c(path),
        str_from_c(old_text),
        str_from_c(new_text),
    ) else {
        return ptr::null_mut();
    };
    let Some(patch) = diffs::unified_diff(path, old, new, context_lines) else {
        return ptr::null_mut();
    };
    c_string_ptr(patch)
}

// MARK: - Cursor `store.db` SQLite & Protobuf Reader

/// Loads `CursorContextUsage` JSON from a Cursor `store.db` file, or NULL if absent.
#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_cursor_store_context_usage_json(
    db_path: *const c_char,
) -> *mut c_char {
    let Some(path) = str_from_c(db_path) else {
        return ptr::null_mut();
    };
    let Some(usage) = cursor_store::load_context_usage_from_db(Path::new(path)) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&usage)
}

/// Decodes `CursorContextUsage` JSON from a raw Cursor `store.db` root protobuf blob.
///
/// # Safety
/// When `blob_ptr` is non-null and `blob_len > 0`, `blob_ptr` must be valid for
/// reads of `blob_len` bytes for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_agent_core_cursor_root_blob_context_usage_json(
    blob_ptr: *const u8,
    blob_len: usize,
) -> *mut c_char {
    if blob_ptr.is_null() || blob_len == 0 {
        return ptr::null_mut();
    }
    // SAFETY: Non-null and non-zero length checked above; caller guarantees readable buffer.
    let slice = unsafe { std::slice::from_raw_parts(blob_ptr, blob_len) };
    let Some((used_tokens, window_limit)) = cursor_store::parse_root_blob_context_usage(slice) else {
        return ptr::null_mut();
    };
    let usage = cursor_store::CursorContextUsage {
        used_tokens,
        window_limit,
        last_used_model: None,
    };
    json_c_string_ptr(&usage)
}

/// Loads `Vec<CursorStoreMessage>` JSON from the Cursor `store.db` matching `transcript_path`.
#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_cursor_store_messages_json(
    transcript_path: *const c_char,
) -> *mut c_char {
    let Some(path) = str_from_c(transcript_path) else {
        return ptr::null_mut();
    };
    let Some(msgs) = cursor_store::load_messages_for_transcript(path) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&msgs)
}

/// Loads `Vec<CursorStoreMessage>` JSON directly from a Cursor `store.db` path.
#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_cursor_store_messages_from_db_json(
    db_path: *const c_char,
) -> *mut c_char {
    let Some(path) = str_from_c(db_path) else {
        return ptr::null_mut();
    };
    let Some(msgs) = cursor_store::load_messages_from_db(Path::new(path)) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&msgs)
}

// MARK: - Subagent Parsers

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_codex_subagent_meta_json(
    path: *const c_char,
) -> *mut c_char {
    let Some(path) = str_from_c(path) else {
        return ptr::null_mut();
    };
    let Some(meta) = subagents::parse_codex_rollout_subagent_meta_path(Path::new(path)) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&meta)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_codex_subagent_meta_prefix_json(
    prefix: *const c_char,
    fallback_thread_id: *const c_char,
) -> *mut c_char {
    let (Some(prefix), Some(fallback)) = (str_from_c(prefix), str_from_c(fallback_thread_id))
    else {
        return ptr::null_mut();
    };
    let Some(meta) = subagents::parse_codex_rollout_subagent_meta_prefix(prefix, fallback) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&meta)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_claude_subagent_meta_json(
    path: *const c_char,
) -> *mut c_char {
    let Some(path) = str_from_c(path) else {
        return ptr::null_mut();
    };
    let Some(meta) = subagents::parse_claude_subagent_meta(Path::new(path)) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&meta)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_claude_subagent_stats_json(
    path: *const c_char,
) -> *mut c_char {
    let Some(path) = str_from_c(path) else {
        return ptr::null_mut();
    };
    let stats = subagents::parse_claude_subagent_jsonl_stats(Path::new(path));
    json_c_string_ptr(&stats)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_codex_rollout_stats_json(
    path: *const c_char,
) -> *mut c_char {
    let Some(path) = str_from_c(path) else {
        return ptr::null_mut();
    };
    let stats = subagents::parse_codex_rollout_stats(Path::new(path));
    json_c_string_ptr(&stats)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_cursor_parent_task_calls_json(
    path: *const c_char,
) -> *mut c_char {
    let Some(path) = str_from_c(path) else {
        return ptr::null_mut();
    };
    let calls = subagents::parse_cursor_parent_task_calls(Path::new(path));
    json_c_string_ptr(&calls)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_cursor_subagent_stats_json(
    path: *const c_char,
) -> *mut c_char {
    let Some(path) = str_from_c(path) else {
        return ptr::null_mut();
    };
    let stats = subagents::parse_cursor_subagent_jsonl(Path::new(path));
    json_c_string_ptr(&stats)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_agy_invoke_subagent_meta_json(
    path: *const c_char,
) -> *mut c_char {
    let Some(path) = str_from_c(path) else {
        return ptr::null_mut();
    };
    let map = subagents::parse_agy_invoke_subagent_metadata(Path::new(path));
    json_c_string_ptr(&map)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_agy_subagent_count(
    parent_session_id: *const c_char,
    transcript_path: *const c_char,
) -> usize {
    let (Some(parent_id), Some(path)) =
        (str_from_c(parent_session_id), str_from_c(transcript_path))
    else {
        return 0;
    };
    subagents::agy_subagent_count(parent_id, Path::new(path))
}

// MARK: - Live Transcript Signals, First-Line CWD, Titles & Model Catalogs

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_latest_codex_signals_json(
    jsonl_text: *const c_char,
) -> *mut c_char {
    let Some(text) = str_from_c(jsonl_text) else {
        return ptr::null_mut();
    };
    let Some(signals) = transcript_signals::parse_latest_codex_signals(text) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&signals)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_latest_codex_signals_at_json(
    path: *const c_char,
) -> *mut c_char {
    let Some(path) = str_from_c(path) else {
        return ptr::null_mut();
    };
    let Some(signals) = transcript_signals::latest_codex_signals_at(Path::new(path)) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&signals)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_parse_latest_claude_signals_json(
    jsonl_text: *const c_char,
) -> *mut c_char {
    let Some(text) = str_from_c(jsonl_text) else {
        return ptr::null_mut();
    };
    let Some(signals) = transcript_signals::parse_latest_claude_signals(text) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&signals)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_latest_claude_signals_at_json(
    path: *const c_char,
) -> *mut c_char {
    let Some(path) = str_from_c(path) else {
        return ptr::null_mut();
    };
    let Some(signals) = transcript_signals::latest_claude_signals_at(Path::new(path)) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&signals)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_extract_codex_first_line_cwd(
    path: *const c_char,
) -> *mut c_char {
    let Some(path) = str_from_c(path) else {
        return ptr::null_mut();
    };
    let Some(cwd) = transcript_signals::extract_codex_first_line_cwd(Path::new(path)) else {
        return ptr::null_mut();
    };
    c_string_ptr(cwd)
}

/// Scans raw first-line Codex/TraeCli JSONL bytes for a session `cwd`.
///
/// # Safety
/// When `bytes_ptr` is non-null and `bytes_len > 0`, `bytes_ptr` must be valid
/// for reads of `bytes_len` bytes for the duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_agent_core_scan_codex_first_line_cwd_bytes(
    bytes_ptr: *const u8,
    bytes_len: usize,
) -> *mut c_char {
    if bytes_ptr.is_null() || bytes_len == 0 {
        return ptr::null_mut();
    }
    // SAFETY: Non-null and non-zero length checked above; caller guarantees readable buffer.
    let slice = unsafe { std::slice::from_raw_parts(bytes_ptr, bytes_len) };
    let Some(cwd) = transcript_signals::scan_codex_first_line_cwd_bytes(slice) else {
        return ptr::null_mut();
    };
    c_string_ptr(cwd)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_extract_transcript_title(
    agent_id: *const c_char,
    path: *const c_char,
) -> *mut c_char {
    let (Some(agent_id), Some(path)) = (str_from_c(agent_id), str_from_c(path)) else {
        return ptr::null_mut();
    };
    let Some(title) = transcript_signals::extract_transcript_title(agent_id, Path::new(path))
    else {
        return ptr::null_mut();
    };
    c_string_ptr(title)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_load_live_model_catalog_json(
    agent_id: *const c_char,
    working_dir: *const c_char,
    home_dir: *const c_char,
) -> *mut c_char {
    let (Some(agent_id), Some(home_dir)) = (str_from_c(agent_id), str_from_c(home_dir)) else {
        return ptr::null_mut();
    };
    let wd = str_from_c(working_dir);
    let snapshot = transcript_signals::load_live_model_catalog(agent_id, wd, Path::new(home_dir));
    json_c_string_ptr(&snapshot)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_static_model_presets_json(
    agent_id: *const c_char,
) -> *mut c_char {
    let Some(agent_id) = str_from_c(agent_id) else {
        return ptr::null_mut();
    };
    let presets = transcript_signals::static_presets(agent_id);
    json_c_string_ptr(&presets)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_format_claude_model_display_name(
    raw_id: *const c_char,
) -> *mut c_char {
    let Some(raw) = str_from_c(raw_id) else {
        return ptr::null_mut();
    };
    c_string_ptr(transcript_signals::format_claude_model_display_name(raw))
}

// MARK: - Launch Flags & Transcript Path Locator

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_extract_launch_flags_argv_json(
    executable_path: *const c_char,
    arguments_json: *const c_char,
) -> *mut c_char {
    let Some(args_str) = str_from_c(arguments_json) else {
        return ptr::null_mut();
    };
    let Ok(args) = serde_json::from_str::<Vec<String>>(args_str) else {
        return ptr::null_mut();
    };
    let exe = str_from_c(executable_path);
    let Some(extracted) = launch_flags::extract_from_argv(exe, &args) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&extracted)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_extract_launch_flags_shell_json(
    command: *const c_char,
) -> *mut c_char {
    let Some(cmd) = str_from_c(command) else {
        return ptr::null_mut();
    };
    let Some(extracted) = launch_flags::extract_from_shell_command(cmd) else {
        return ptr::null_mut();
    };
    json_c_string_ptr(&extracted)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_merge_permission_mode_json(
    raw_mode: *const c_char,
    agent_id: *const c_char,
    arguments_json: *const c_char,
    override_existing: bool,
) -> *mut c_char {
    let (Some(agent_id), Some(args_str)) = (str_from_c(agent_id), str_from_c(arguments_json))
    else {
        return ptr::null_mut();
    };
    let Ok(args) = serde_json::from_str::<Vec<String>>(args_str) else {
        return ptr::null_mut();
    };
    let raw = str_from_c(raw_mode);
    let merged = launch_flags::merging_permission_mode(
        raw,
        agent_id,
        &args,
        override_existing,
        global_registry(),
    );
    json_c_string_ptr(&merged)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_deduplicate_arguments_json(
    arguments_json: *const c_char,
) -> *mut c_char {
    let Some(args_str) = str_from_c(arguments_json) else {
        return ptr::null_mut();
    };
    let Ok(args) = serde_json::from_str::<Vec<String>>(args_str) else {
        return ptr::null_mut();
    };
    let deduped = launch_flags::deduplicate_arguments(&args);
    json_c_string_ptr(&deduped)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_agent_core_locate_transcript_path(
    executor_id: *const c_char,
    cli_session_id: *const c_char,
    workspace_path: *const c_char,
    adeck_daemon_data_dir: *const c_char,
    home_dir: *const c_char,
) -> *mut c_char {
    let (Some(exec), Some(session), Some(data_dir), Some(home)) = (
        str_from_c(executor_id),
        str_from_c(cli_session_id),
        str_from_c(adeck_daemon_data_dir),
        str_from_c(home_dir),
    ) else {
        return ptr::null_mut();
    };
    let ws = str_from_c(workspace_path);
    let Some(found) = transcript_paths::locate_underlying_cli_transcript(
        exec,
        session,
        ws,
        Path::new(data_dir),
        Path::new(home),
    ) else {
        return ptr::null_mut();
    };
    c_string_ptr(found)
}

// MARK: - Stateful Streaming Stdout Decoder

/// Opaque handle to a stateful streaming stdout decoder.
pub struct AdeckStreamDecoder {
    inner: Option<Box<dyn StreamDecoder>>,
}

/// Creates a stateful streaming decoder for an agent ID or alias.
#[unsafe(no_mangle)]
pub extern "C" fn adeck_stream_decoder_new(agent_id: *const c_char) -> *mut AdeckStreamDecoder {
    let decoder = str_from_c(agent_id)
        .and_then(|id| global_registry().driver(id))
        .map(|d| d.create_stream_decoder())
        .unwrap_or_else(|| Box::new(crate::drivers::plain_text::PlainTextStreamDecoder::new()));
    Box::into_raw(Box::new(AdeckStreamDecoder {
        inner: Some(decoder),
    }))
}

/// Feeds a single newline-delimited stdout line and returns a JSON array of `CanonicalEvent`.
///
/// # Safety
/// `handle` must be null or a live pointer created by `adeck_stream_decoder_new`
/// with exclusive mutable access; `line` must be null or a valid NUL-terminated C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_stream_decoder_push_line_json(
    handle: *mut AdeckStreamDecoder,
    line: *const c_char,
) -> *mut c_char {
    // SAFETY: Caller guarantees `handle` is null or exclusively borrowed and live.
    let Some(wrapper) = (unsafe { handle.as_mut() }) else {
        return ptr::null_mut();
    };
    let Some(decoder) = wrapper.inner.as_mut() else {
        return ptr::null_mut();
    };
    let Some(line_str) = str_from_c(line) else {
        return ptr::null_mut();
    };
    let events = decoder.push_line(line_str);
    json_c_string_ptr(&events)
}

/// Finalizes the streaming decoder and returns `StreamFinishResult` JSON.
///
/// # Safety
/// `handle` must be null or a live pointer created by `adeck_stream_decoder_new`
/// with exclusive mutable access; `stderr_text` must be null or a valid NUL-terminated C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_stream_decoder_finish_json(
    handle: *mut AdeckStreamDecoder,
    stderr_text: *const c_char,
) -> *mut c_char {
    // SAFETY: Caller guarantees `handle` is null or exclusively borrowed and live.
    let Some(wrapper) = (unsafe { handle.as_mut() }) else {
        return ptr::null_mut();
    };
    let Some(decoder) = wrapper.inner.take() else {
        return ptr::null_mut();
    };
    let stderr = str_from_c(stderr_text).unwrap_or("");
    let result = decoder.finish(stderr);
    json_c_string_ptr(&result)
}

/// Opaque handle to a streaming first-line Codex/TraeCli `cwd` scanner.
pub struct AdeckCodexCwdScanner {
    inner: transcript_signals::SessionMetadataCwdScanner,
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_codex_cwd_scanner_new() -> *mut AdeckCodexCwdScanner {
    Box::into_raw(Box::new(AdeckCodexCwdScanner {
        inner: transcript_signals::SessionMetadataCwdScanner::new(),
    }))
}

/// Feeds raw bytes into a streaming first-line `cwd` scanner.
///
/// # Safety
/// `handle` must be null or a live pointer from `adeck_codex_cwd_scanner_new`
/// with exclusive mutable access; when `bytes_ptr` is non-null and `bytes_len > 0`,
/// `bytes_ptr` must be valid for reads of `bytes_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_codex_cwd_scanner_consume(
    handle: *mut AdeckCodexCwdScanner,
    bytes_ptr: *const u8,
    bytes_len: usize,
) -> *mut c_char {
    // SAFETY: Caller guarantees `handle` is null or exclusively borrowed and live.
    let Some(scanner) = (unsafe { handle.as_mut() }) else {
        return ptr::null_mut();
    };
    if bytes_ptr.is_null() || bytes_len == 0 {
        return ptr::null_mut();
    }
    // SAFETY: Non-null and non-zero length checked above; caller guarantees readable buffer.
    let slice = unsafe { std::slice::from_raw_parts(bytes_ptr, bytes_len) };
    let Some(cwd) = scanner.inner.consume(slice) else {
        return ptr::null_mut();
    };
    c_string_ptr(cwd)
}

/// Returns whether the streaming `cwd` scanner has finished scanning.
///
/// # Safety
/// `handle` must be null or a live pointer from `adeck_codex_cwd_scanner_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_codex_cwd_scanner_is_finished(
    handle: *const AdeckCodexCwdScanner,
) -> bool {
    // SAFETY: Caller guarantees `handle` is null or valid for shared reference reads.
    let Some(scanner) = (unsafe { handle.as_ref() }) else {
        return true;
    };
    scanner.inner.is_finished()
}

/// Frees a scanner handle created by `adeck_codex_cwd_scanner_new`.
///
/// # Safety
/// `handle` must be null or a live pointer returned by `adeck_codex_cwd_scanner_new`
/// that has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_codex_cwd_scanner_free(handle: *mut AdeckCodexCwdScanner) {
    if !handle.is_null() {
        // SAFETY: Caller guarantees `handle` came from `Box::into_raw` and is freed once.
        unsafe {
            let _ = Box::from_raw(handle);
        }
    }
}

/// Frees a decoder handle created by `adeck_stream_decoder_new`.
///
/// # Safety
/// `handle` must be null or a live pointer returned by `adeck_stream_decoder_new`
/// that has not already been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_stream_decoder_free(handle: *mut AdeckStreamDecoder) {
    if !handle.is_null() {
        // SAFETY: Caller guarantees `handle` came from `Box::into_raw` and is freed once.
        unsafe {
            let _ = Box::from_raw(handle);
        }
    }
}
