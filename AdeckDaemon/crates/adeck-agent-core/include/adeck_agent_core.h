#ifndef ADECK_AGENT_CORE_H
#define ADECK_AGENT_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Opaque handle to a stateful streaming stdout decoder in adeck-agent-core.
typedef struct AdeckStreamDecoder AdeckStreamDecoder;

// Opaque handle to a streaming first-line Codex/TraeCli `cwd` scanner.
typedef struct AdeckCodexCwdScanner AdeckCodexCwdScanner;

// Frees any UTF-8 C string returned by adeck_agent_core_* / adeck_stream_decoder_* functions.
void adeck_agent_core_string_free(char *ptr);

// Returns the desktop-compatible `{"agents": [...]}` manifest JSON derived from
// the single canonical `agent-manifest.json`.
char *adeck_agent_core_desktop_manifest_json(void);

// Normalizes an agent ID / binary / alias to the canonical desktop agent ID
// (e.g. "google-antigravity" -> "agy", "cursor-agent" -> "cursor").
char *adeck_agent_core_canonical_desktop_id(const char *raw_id);

// Returns JSON-encoded DriverCapabilities for an agent ID or alias, or NULL if unknown.
char *adeck_agent_core_driver_capabilities_json(const char *id_or_alias);

// Parses aggregate TokenUsage JSON from an on-disk transcript path. Returns NULL if absent.
char *adeck_agent_core_parse_token_usage_json(const char *agent_id, const char *path);

// Parses timestamped UsageTurn[] JSON array from an on-disk transcript path.
char *adeck_agent_core_parse_token_usage_turns_json(
    const char *agent_id,
    const char *path,
    double fallback_epoch_secs
);

// Parses canonical TranscriptDocument JSON from an on-disk transcript path.
char *adeck_agent_core_parse_transcript_json(const char *agent_id, const char *path);

// Tool Use & Code Diff Parsers
char *adeck_agent_core_parse_tool_uses_json(const char *agent_id, const char *path);
char *adeck_agent_core_parse_code_diffs_json(const char *agent_id, const char *path);
char *adeck_agent_core_parse_codex_apply_patch_json(const char *patch_text);
char *adeck_agent_core_unified_diff(
    const char *path,
    const char *old_text,
    const char *new_text,
    size_t context_lines
);

// Cursor `store.db` SQLite & Protobuf Reader
char *adeck_agent_core_cursor_store_context_usage_json(const char *db_path);
char *adeck_agent_core_cursor_root_blob_context_usage_json(
    const uint8_t *blob_ptr,
    size_t blob_len
);
char *adeck_agent_core_cursor_store_messages_json(const char *transcript_path);
char *adeck_agent_core_cursor_store_messages_from_db_json(const char *db_path);

// Subagent Parsers
char *adeck_agent_core_parse_codex_subagent_meta_json(const char *path);
char *adeck_agent_core_parse_codex_subagent_meta_prefix_json(
    const char *prefix,
    const char *fallback_thread_id
);
char *adeck_agent_core_parse_claude_subagent_meta_json(const char *path);
char *adeck_agent_core_parse_claude_subagent_stats_json(const char *path);
char *adeck_agent_core_parse_codex_rollout_stats_json(const char *path);
char *adeck_agent_core_parse_cursor_parent_task_calls_json(const char *path);
char *adeck_agent_core_parse_cursor_subagent_stats_json(const char *path);
char *adeck_agent_core_parse_agy_invoke_subagent_meta_json(const char *path);
size_t adeck_agent_core_agy_subagent_count(
    const char *parent_session_id,
    const char *transcript_path
);

// Live Transcript Signals, First-Line CWD, Titles & Model Catalogs
char *adeck_agent_core_parse_latest_codex_signals_json(const char *jsonl_text);
char *adeck_agent_core_latest_codex_signals_at_json(const char *path);
char *adeck_agent_core_parse_latest_claude_signals_json(const char *jsonl_text);
char *adeck_agent_core_latest_claude_signals_at_json(const char *path);
char *adeck_agent_core_extract_codex_first_line_cwd(const char *path);
char *adeck_agent_core_scan_codex_first_line_cwd_bytes(
    const uint8_t *bytes_ptr,
    size_t bytes_len
);
char *adeck_agent_core_extract_transcript_title(const char *agent_id, const char *path);
char *adeck_agent_core_load_live_model_catalog_json(
    const char *agent_id,
    const char *working_dir,
    const char *home_dir
);
char *adeck_agent_core_static_model_presets_json(const char *agent_id);
char *adeck_agent_core_format_claude_model_display_name(const char *raw_id);

// Launch Flags & Transcript Path Locator
char *adeck_agent_core_extract_launch_flags_argv_json(
    const char *executable_path,
    const char *arguments_json
);
char *adeck_agent_core_extract_launch_flags_shell_json(const char *command);
char *adeck_agent_core_merge_permission_mode_json(
    const char *raw_mode,
    const char *agent_id,
    const char *arguments_json,
    bool override_existing
);
char *adeck_agent_core_deduplicate_arguments_json(const char *arguments_json);
char *adeck_agent_core_locate_transcript_path(
    const char *executor_id,
    const char *cli_session_id,
    const char *workspace_path,
    const char *adeck_daemon_data_dir,
    const char *home_dir
);

// Streaming Codex/TraeCli first-line CWD scanner
AdeckCodexCwdScanner *adeck_codex_cwd_scanner_new(void);
char *adeck_codex_cwd_scanner_consume(
    AdeckCodexCwdScanner *handle,
    const uint8_t *bytes_ptr,
    size_t bytes_len
);
bool adeck_codex_cwd_scanner_is_finished(const AdeckCodexCwdScanner *handle);
void adeck_codex_cwd_scanner_free(AdeckCodexCwdScanner *handle);

// Stateful Streaming Stdout Decoder
AdeckStreamDecoder *adeck_stream_decoder_new(const char *agent_id);
char *adeck_stream_decoder_push_line_json(AdeckStreamDecoder *handle, const char *line);
char *adeck_stream_decoder_finish_json(AdeckStreamDecoder *handle, const char *stderr_text);
void adeck_stream_decoder_free(AdeckStreamDecoder *handle);

#ifdef __cplusplus
}
#endif

#endif /* ADECK_AGENT_CORE_H */
