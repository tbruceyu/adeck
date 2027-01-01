#ifndef ADECK_REMOTE_CORE_H
#define ADECK_REMOTE_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AdeckRcClientE2eeSession AdeckRcClientE2eeSession;
typedef struct AdeckRcP2pClientCodec AdeckRcP2pClientCodec;
typedef struct AdeckRcFrameReassembler AdeckRcFrameReassembler;
typedef struct AdeckRcBubbleEngine AdeckRcBubbleEngine;

/* Status codes returned by AdeckRemoteCore C FFI functions. */
enum AdeckRcStatus {
    ADECK_RC_OK = 0,
    ADECK_RC_ERR_INVALID_ARGUMENT = 1,
    ADECK_RC_ERR_INVALID_BASE64 = 2,
    ADECK_RC_ERR_INVALID_KEY_LENGTH = 3,
    ADECK_RC_ERR_ALL_ZERO_KEY = 4,
    ADECK_RC_ERR_INVALID_HANDSHAKE = 5,
    ADECK_RC_ERR_HOST_KEY_MISMATCH = 6,
    ADECK_RC_ERR_AUTH_FAILED = 7,
    ADECK_RC_ERR_SESSION_NOT_READY = 8,
    ADECK_RC_ERR_PROTOCOL = 9,
    ADECK_RC_ERR_OTHER = -1
};

/* P2P incoming event tags returned by `adeck_rc_p2p_client_handle_incoming`. */
enum AdeckRcP2pEvent {
    ADECK_RC_P2P_SEND_CONFIRM = 1,
    ADECK_RC_P2P_CONFIRMED = 2,
    ADECK_RC_P2P_PLAINTEXT = 3,
    ADECK_RC_P2P_HOST_KEY_MISMATCH = 4,
    ADECK_RC_P2P_DECRYPT_WARNING = 5
};

/* Chunk reassembler step results returned by `adeck_rc_frame_reassembler_push`. */
enum AdeckRcReassemblerStep {
    ADECK_RC_REASSEMBLE_NEED_MORE = 0,
    ADECK_RC_REASSEMBLE_COMPLETE = 1,
    ADECK_RC_REASSEMBLE_ERROR = 2
};

/* Control-socket heartbeat watchdog decisions. */
enum AdeckRcHeartbeatDecision {
    ADECK_RC_HEARTBEAT_HEALTHY = 0,
    ADECK_RC_HEARTBEAT_PROBE_NOW = 1,
    ADECK_RC_HEARTBEAT_STALE_CLOSE = 2
};

/* Memory deallocation helpers for values returned by `adeck_rc_*`. */
void adeck_rc_string_free(char *ptr);
void adeck_rc_bytes_free(uint8_t *ptr, size_t len);

/* X25519 keypair, fingerprint, TOFU & policy helpers. */
char *adeck_rc_keypair_generate_json(void);
char *adeck_rc_keypair_from_secret_json(
    const uint8_t *secret_ptr,
    size_t secret_len,
    int32_t *out_status
);
int32_t adeck_rc_decode_canonical_b64(
    const char *value,
    size_t expected_len_or_zero,
    uint8_t **out_ptr,
    size_t *out_len
);
int32_t adeck_rc_decode_public_key_b64(
    const char *value,
    uint8_t **out_ptr,
    size_t *out_len
);
char *adeck_rc_fingerprint_hex(const uint8_t *pub_ptr, size_t pub_len);
char *adeck_rc_short_fingerprint(const uint8_t *pub_ptr, size_t pub_len);
char *adeck_rc_evaluate_tofu_pin_json(
    const char *pinned_key_b64_or_null,
    const char *advertised_key_b64,
    int32_t *out_status
);
char *adeck_rc_splice_close_code_error(uint16_t close_code);
bool adeck_rc_host_lacks_p2p_e2ee_json(const char *capabilities_json_or_null);

/* Client-side E2EE v2 session (Splice & P2P). */
AdeckRcClientE2eeSession *adeck_rc_client_e2ee_new(
    const char *expected_host_pub_b64,
    const char *transport,
    const char *device_id,
    const char *connection_id,
    int32_t *out_status
);
AdeckRcClientE2eeSession *adeck_rc_client_e2ee_new_deterministic(
    const char *expected_host_pub_b64,
    const char *transport,
    const char *device_id,
    const char *connection_id,
    const uint8_t *client_secret_ptr,
    size_t client_secret_len,
    const uint8_t *client_nonce_ptr,
    size_t client_nonce_len,
    int32_t *out_status
);
void adeck_rc_client_e2ee_free(AdeckRcClientE2eeSession *session);
char *adeck_rc_client_e2ee_hello_json(const AdeckRcClientE2eeSession *session);
int32_t adeck_rc_client_e2ee_accept_ready_json(
    AdeckRcClientE2eeSession *session,
    const char *ready_json,
    char **out_mismatch_json_or_null
);
char *adeck_rc_client_e2ee_transcript_hash_b64(const AdeckRcClientE2eeSession *session);
char *adeck_rc_client_e2ee_seal_confirm_text(
    AdeckRcClientE2eeSession *session,
    int32_t *out_status
);
int32_t adeck_rc_client_e2ee_verify_confirmed_text(
    AdeckRcClientE2eeSession *session,
    const char *confirmed_b64
);
bool adeck_rc_client_e2ee_is_confirmed(const AdeckRcClientE2eeSession *session);
bool adeck_rc_client_e2ee_exceeded_decrypt_failures(const AdeckRcClientE2eeSession *session);
char *adeck_rc_client_e2ee_seal_text(
    AdeckRcClientE2eeSession *session,
    const char *plaintext,
    int32_t *out_status
);
int32_t adeck_rc_client_e2ee_seal_binary(
    AdeckRcClientE2eeSession *session,
    const uint8_t *plaintext_ptr,
    size_t plaintext_len,
    uint8_t **out_ptr,
    size_t *out_len
);
char *adeck_rc_client_e2ee_open_text(
    AdeckRcClientE2eeSession *session,
    const char *frame_b64,
    int32_t *out_status
);
int32_t adeck_rc_client_e2ee_open_binary(
    AdeckRcClientE2eeSession *session,
    const uint8_t *frame_ptr,
    size_t frame_len,
    uint8_t **out_ptr,
    size_t *out_len
);

/* Client-side P2P E2EE v2 DataChannel codec. */
AdeckRcP2pClientCodec *adeck_rc_p2p_client_new(
    const char *expected_host_pub_b64,
    const char *device_id,
    const char *connection_id,
    int32_t *out_status
);
void adeck_rc_p2p_client_free(AdeckRcP2pClientCodec *codec);
int32_t adeck_rc_p2p_client_hello_bytes(
    const AdeckRcP2pClientCodec *codec,
    uint8_t **out_ptr,
    size_t *out_len
);
bool adeck_rc_p2p_client_is_ready(const AdeckRcP2pClientCodec *codec);
int32_t adeck_rc_p2p_client_handle_incoming(
    AdeckRcP2pClientCodec *codec,
    const uint8_t *data_ptr,
    size_t data_len,
    int32_t *out_event_tag,
    uint8_t **out_bytes_ptr,
    size_t *out_bytes_len,
    char **out_mismatch_json_or_null
);
int32_t adeck_rc_p2p_client_seal_outbound(
    AdeckRcP2pClientCodec *codec,
    const uint8_t *plaintext_ptr,
    size_t plaintext_len,
    size_t max_wire_bytes,
    uint8_t **out_ptr,
    size_t *out_len
);

/* WebRTC DataChannel 4-byte length-prefixed frame reassembler. */
AdeckRcFrameReassembler *adeck_rc_frame_reassembler_new(size_t max_wire_frame_bytes);
void adeck_rc_frame_reassembler_free(AdeckRcFrameReassembler *reassembler);
int32_t adeck_rc_frame_reassembler_push(
    AdeckRcFrameReassembler *reassembler,
    const uint8_t *data_ptr,
    size_t data_len,
    uint8_t **out_ptr,
    size_t *out_len
);
void adeck_rc_frame_reassembler_reset_and_close(AdeckRcFrameReassembler *reassembler);

/* Canonical terminal title & presentation resolver. */
char *adeck_rc_resolve_terminal_title(
    const char *title_override_or_null,
    const char *agent_title_or_null,
    const char *surface_title,
    const char *working_directory_or_null,
    const char *remote_host_or_null,
    const char *fallback_title
);
char *adeck_rc_resolve_terminal_presentation_json(
    const char *name,
    const char *cwd_or_null,
    const char *agent_name_or_null,
    const char *remote_host_or_null,
    const char *matching_agent_title_or_null,
    const char *matching_agent_cwd_or_null,
    const char *matching_agent_display_name_or_null,
    bool has_matching_agent,
    const char *device_name,
    const char *fallback_title
);

/* Control-socket heartbeat watchdog. */
int32_t adeck_rc_evaluate_socket_heartbeat(
    double now_sec,
    double opened_at_sec,
    double last_pong_sec,
    double last_activity_sec,
    double last_tick_sec,
    double probe_grace_until_sec,
    bool has_pong,
    int64_t tick_index
);

/* Cross-platform floating guidance bubble state machine (`adeck-protocol::floating_bubble`). */
AdeckRcBubbleEngine *adeck_rc_bubble_engine_new(
    const char *platform,
    const char *state_json_or_null,
    int64_t wall_clock_epoch_ms
);
void adeck_rc_bubble_engine_free(AdeckRcBubbleEngine *engine);
char *adeck_rc_bubble_engine_catalog_json(const AdeckRcBubbleEngine *engine);
char *adeck_rc_bubble_engine_evaluate_json(
    const AdeckRcBubbleEngine *engine,
    const char *context_json,
    uint64_t now_ms,
    int64_t wall_clock_epoch_ms
);
bool adeck_rc_bubble_engine_can_show_immediate_p0(
    const AdeckRcBubbleEngine *engine,
    const char *bubble_id,
    const char *active_surface,
    uint64_t now_ms
);
char *adeck_rc_bubble_engine_apply_action_json(
    const AdeckRcBubbleEngine *engine,
    const char *action_json,
    uint64_t now_ms
);
char *adeck_rc_bubble_engine_export_state_json(const AdeckRcBubbleEngine *engine);

#ifdef __cplusplus
}
#endif

#endif /* ADECK_REMOTE_CORE_H */
