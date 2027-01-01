#ifndef ADECK_DESK_CORE_H
#define ADECK_DESK_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AdeckDeskBroker AdeckDeskBroker;
typedef struct AdeckDeskCancelToken AdeckDeskCancelToken;
typedef struct AdeckDeskDaemonClient AdeckDeskDaemonClient;
typedef struct AdeckDeskBubbleEngine AdeckDeskBubbleEngine;

/* Status codes returned by broker & daemon RPC functions. */
enum AdeckDeskStatus {
    ADECK_DESK_OK = 0,
    ADECK_DESK_ERR_CANCELLED = 1,
    ADECK_DESK_ERR_PAYLOAD_TOO_LARGE = 2,
    ADECK_DESK_ERR_INVALID_IMAGE = 3,
    ADECK_DESK_ERR_UNAVAILABLE = 4,
    ADECK_DESK_ERR_TIMEOUT = 5,
    ADECK_DESK_ERR_REMOTE = 6,
    ADECK_DESK_ERR_HTTP = 7,
    ADECK_DESK_ERR_OTHER = -1
};

/*
 * Callback invoked on a background thread for each connecting peer whose UID
 * matched the current user. Write the owning UTF-8 `surface_id` into
 * `out_surface_id` (NUL-terminated, capacity `out_cap`) and return `true` to
 * accept; return `false` to reject and close immediately.
 */
typedef bool (*adeck_desk_peer_resolver_fn)(
    int32_t peer_pid,
    const char *exe_path,
    char *out_surface_id,
    size_t out_cap,
    void *ctx
);

/* Callback invoked when a surface channel connects or disconnects. */
typedef void (*adeck_desk_state_cb_fn)(
    const char *surface_id,
    bool connected,
    void *ctx
);

/* Callback invoked after each 256 KiB upload chunk with progress in [0.0, 1.0]. */
typedef void (*adeck_desk_progress_cb_fn)(
    double progress,
    void *ctx
);

/* Memory deallocation helpers for buffers returned by `adeck_desk_*` functions. */
void adeck_desk_string_free(char *ptr);
void adeck_desk_bytes_free(uint8_t *ptr, size_t len);

/* Protocol limits & pure utilities. */
size_t adeck_desk_max_single_image_bytes(void);
size_t adeck_desk_max_batch_image_bytes(void);
size_t adeck_desk_clipboard_auto_compress_threshold_bytes(void);
char *adeck_desk_detect_image_ext(const uint8_t *data, size_t len);
char *adeck_desk_make_safe_image_filename(const char *preferred_ext, const char *random_token_or_null);
char *adeck_desk_format_path_for_paste(const char *path);
char *adeck_desk_shell_quote_posix(const char *value);
char *adeck_desk_helper_script_py(void);

/* Cross-platform OS peer identity helpers. */
bool adeck_desk_peer_is_ssh_client(const char *exe_path);
bool adeck_desk_peer_has_ancestor(int32_t pid, int32_t ancestor_pid, size_t max_depth);
int32_t adeck_desk_peer_parent_pid(int32_t pid);
char *adeck_desk_peer_executable_path(int32_t pid);

/* Broker lifecycle & surface registry. */
AdeckDeskBroker *adeck_desk_broker_new(void);
void adeck_desk_broker_free(AdeckDeskBroker *broker);
void adeck_desk_broker_set_peer_resolver(
    AdeckDeskBroker *broker,
    adeck_desk_peer_resolver_fn resolver,
    void *ctx
);
void adeck_desk_broker_set_state_callback(
    AdeckDeskBroker *broker,
    adeck_desk_state_cb_fn cb,
    void *ctx
);
char *adeck_desk_broker_start(
    AdeckDeskBroker *broker,
    const char *custom_dir_or_null,
    char **out_error
);
void adeck_desk_broker_stop(AdeckDeskBroker *broker);
char *adeck_desk_broker_socket_path(const AdeckDeskBroker *broker);
void adeck_desk_broker_register_surface(AdeckDeskBroker *broker, const char *surface_id);
void adeck_desk_broker_unregister_surface(AdeckDeskBroker *broker, const char *surface_id);
char *adeck_desk_broker_snapshot_surfaces_json(const AdeckDeskBroker *broker);
bool adeck_desk_broker_has_live_channel(const AdeckDeskBroker *broker, const char *surface_id);
void adeck_desk_broker_disconnect_surface(AdeckDeskBroker *broker, const char *surface_id);

/* Cooperative cancellation token for chunked image uploads. */
AdeckDeskCancelToken *adeck_desk_cancel_token_new(void);
void adeck_desk_cancel_token_cancel(const AdeckDeskCancelToken *token);
void adeck_desk_cancel_token_free(AdeckDeskCancelToken *token);

/* Streamed chunked image upload with progress and instant `.part` cleanup on cancel. */
int32_t adeck_desk_broker_upload_image(
    const AdeckDeskBroker *broker,
    const char *surface_id,
    const uint8_t *data_ptr,
    size_t data_len,
    const char *preferred_ext,
    uint64_t timeout_per_chunk_ms,
    const AdeckDeskCancelToken *cancel_token_or_null,
    adeck_desk_progress_cb_fn progress_cb_or_null,
    void *progress_ctx,
    char **out_remote_path,
    size_t *out_byte_count,
    char **out_error
);

/* Generic authenticated RPC call (JSON header + optional binary payload). */
int32_t adeck_desk_broker_request_json(
    const AdeckDeskBroker *broker,
    const char *surface_id,
    const char *op,
    const char *fields_json,
    const uint8_t *payload_ptr,
    size_t payload_len,
    uint64_t timeout_ms,
    char **out_header_json,
    uint8_t **out_payload_ptr,
    size_t *out_payload_len,
    char **out_error
);

/* Callback invoked for each Server-Sent Event decoded by `adeck_desk_daemon_client_stream_sse`. */
typedef void (*adeck_desk_sse_event_cb_fn)(
    int64_t seq,
    const char *event_type,
    const char *raw_json,
    void *ctx
);

/* OpenSSH config parser (returns owned JSON array of host entries). */
char *adeck_desk_ssh_config_load_default_json(const char *home_dir_or_null);
char *adeck_desk_ssh_config_parse_file_json(const char *path, const char *ssh_dir_or_null);
char *adeck_desk_ssh_config_parse_contents_json(const char *contents);

/* SSH connection identity, prompt directory parser & clone command builder. */
char *adeck_desk_ssh_identity_parse_json(const char *args_json);
char *adeck_desk_ssh_identity_parse_wrapper_json(const char *args_json);
bool adeck_desk_ssh_is_non_interactive_transport(const char *args_json);
char *adeck_desk_ssh_parse_prompt_directory(
    const char *visible_text,
    const char *endpoint_host,
    const char *local_hostnames_json
);
char *adeck_desk_ssh_parse_invocation_json(const char *ssh_args_json);
bool adeck_desk_ssh_is_generated_remote_cd(const char *command);
char *adeck_desk_ssh_remote_cd_command(const char *remote_dir_or_null);
char *adeck_desk_ssh_apply_remote_directory_json(
    const char *remote_dir_or_null,
    const char *ssh_args_json
);
char *adeck_desk_ssh_parse_wrapper_invocation_json(const char *args_json);
char *adeck_desk_ssh_wrapper_flags_json(bool ssh_env, bool ssh_terminfo);
char *adeck_desk_ssh_strip_ghostty_env_json(const char *ssh_args_json);
char *adeck_desk_ssh_env_prefix_tokens_json(
    const char *terminal_env_json,
    const char *inherited_env_json
);

/* Remote workspace parsers & SHA-256 local cache path layout. */
char *adeck_desk_remote_normalize_path(const char *raw);
char *adeck_desk_remote_cache_relative_path(
    const char *category,
    const char *host_key,
    const char *remote_path,
    const char *default_filename
);
char *adeck_desk_remote_parse_dir_listing_json(const uint8_t *data, size_t len);
char *adeck_desk_remote_parse_agent_sessions_json(const uint8_t *data, size_t len);
char *adeck_desk_remote_parse_installed_clis_json(const uint8_t *data, size_t len);
char *adeck_desk_remote_resolve_terminal_title(
    const char *title_override_or_null,
    const char *agent_title_or_null,
    const char *surface_title,
    const char *working_directory_or_null,
    const char *remote_host_or_null,
    const char *fallback_title
);

/* Unified AdeckDaemon path resolution, HTTP/1.1 loopback/UDS transport & SSE streaming. */
char *adeck_desk_daemon_resolve_paths_json(
    const char *home_dir,
    bool is_debug,
    uint32_t uid,
    const char *env_json_or_null
);
char *adeck_desk_daemon_load_live_endpoint_json(
    const char *endpoint_file,
    const char *expected_data_dir_or_null
);
char *adeck_desk_daemon_parse_http_headers_json(const uint8_t *header_data, size_t len);
bool adeck_desk_daemon_decode_chunked_body(
    const uint8_t *raw_ptr,
    size_t raw_len,
    uint8_t **out_ptr,
    size_t *out_len
);
AdeckDeskDaemonClient *adeck_desk_daemon_client_new(
    const char *endpoint_file_or_null,
    const char *expected_data_dir_or_null,
    const char *socket_path_or_null
);
void adeck_desk_daemon_client_free(AdeckDeskDaemonClient *client);
void adeck_desk_daemon_client_invalidate_cache(const AdeckDeskDaemonClient *client);
char *adeck_desk_daemon_client_resolve_endpoint_json(const AdeckDeskDaemonClient *client);
int32_t adeck_desk_daemon_client_request(
    const AdeckDeskDaemonClient *client,
    const char *method,
    const char *path,
    const char *headers_json_or_null,
    const uint8_t *body_ptr_or_null,
    size_t body_len,
    uint64_t timeout_ms,
    bool retry_on_transport_reset,
    const AdeckDeskCancelToken *cancel_token_or_null,
    const char *endpoint_override_json_or_null,
    int32_t *out_http_status,
    char **out_etag,
    uint8_t **out_body_ptr,
    size_t *out_body_len,
    char **out_error_code,
    char **out_error
);
int32_t adeck_desk_daemon_client_stream_sse(
    const AdeckDeskDaemonClient *client,
    const char *method,
    const char *path,
    const uint8_t *body_ptr_or_null,
    size_t body_len,
    int64_t initial_seq,
    uint64_t connect_timeout_ms,
    const AdeckDeskCancelToken *cancel_token_or_null,
    const char *endpoint_override_json_or_null,
    adeck_desk_sse_event_cb_fn event_cb,
    void *event_ctx,
    int32_t *out_http_status,
    char **out_error
);

/* Cross-platform floating guidance bubble state machine (`adeck-protocol::floating_bubble`). */
AdeckDeskBubbleEngine *adeck_desk_bubble_engine_new(
    const char *platform,
    const char *state_json_or_null,
    int64_t wall_clock_epoch_ms
);
void adeck_desk_bubble_engine_free(AdeckDeskBubbleEngine *engine);
char *adeck_desk_bubble_engine_catalog_json(const AdeckDeskBubbleEngine *engine);
char *adeck_desk_bubble_engine_evaluate_json(
    const AdeckDeskBubbleEngine *engine,
    const char *context_json,
    uint64_t now_ms,
    int64_t wall_clock_epoch_ms
);
bool adeck_desk_bubble_engine_can_show_immediate_p0(
    const AdeckDeskBubbleEngine *engine,
    const char *bubble_id,
    const char *active_surface,
    uint64_t now_ms
);
char *adeck_desk_bubble_engine_apply_action_json(
    const AdeckDeskBubbleEngine *engine,
    const char *action_json,
    uint64_t now_ms
);
char *adeck_desk_bubble_engine_export_state_json(const AdeckDeskBubbleEngine *engine);

#ifdef __cplusplus
}
#endif

#endif /* ADECK_DESK_CORE_H */
