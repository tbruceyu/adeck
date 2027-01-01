//! C-ABI FFI surface exposing `adeck-protocol`'s E2EE v2 client session,
//! P2P E2EE codec, WebRTC chunk reassembler, TOFU evaluation, heartbeat
//! watchdog, and canonical terminal title resolver to Apple (iOS/macOS) and
//! future Android/Linux/Windows clients.

use std::ffi::{CStr, CString, c_char};
use std::ptr;
use std::slice;

use adeck_protocol::FrameReassembler;
use adeck_protocol::client_policy::{
    P2pClientE2eeCodec, P2pClientIncoming, evaluate_socket_heartbeat, evaluate_tofu_pin,
    host_lacks_p2p_e2ee_capability, map_splice_close_code,
};
use adeck_protocol::e2ee::{
    ClientE2eeV2Session, ClientReadyVerdict, E2eeKeypair, E2eeV2Context, E2eeV2Ready,
    decode_canonical_b64, decode_public_key_b64, public_key_fingerprint_hex,
    public_key_short_fingerprint,
};
use adeck_protocol::remote_title::{resolve_terminal_presentation, resolve_terminal_title};

// Status codes matching `enum AdeckRcStatus` in `adeck_remote_core.h`.
const STATUS_OK: i32 = 0;
const STATUS_ERR_INVALID_ARGUMENT: i32 = 1;
const STATUS_ERR_INVALID_BASE64: i32 = 2;
const STATUS_ERR_INVALID_KEY_LENGTH: i32 = 3;
const STATUS_ERR_ALL_ZERO_KEY: i32 = 4;
const STATUS_ERR_INVALID_HANDSHAKE: i32 = 5;
const STATUS_ERR_HOST_KEY_MISMATCH: i32 = 6;
const STATUS_ERR_AUTH_FAILED: i32 = 7;
const STATUS_ERR_SESSION_NOT_READY: i32 = 8;
const STATUS_ERR_OTHER: i32 = -1;

// P2P event tags matching `enum AdeckRcP2pEvent`.
const P2P_EVENT_SEND_CONFIRM: i32 = 1;
const P2P_EVENT_CONFIRMED: i32 = 2;
const P2P_EVENT_PLAINTEXT: i32 = 3;
const P2P_EVENT_HOST_KEY_MISMATCH: i32 = 4;
const P2P_EVENT_DECRYPT_WARNING: i32 = 5;

// Chunk reassembler step codes matching `enum AdeckRcReassemblerStep`.
const REASSEMBLE_NEED_MORE: i32 = 0;
const REASSEMBLE_COMPLETE: i32 = 1;
const REASSEMBLE_ERROR: i32 = 2;

pub struct AdeckRcClientE2eeSession(ClientE2eeV2Session);
pub struct AdeckRcP2pClientCodec(P2pClientE2eeCodec);
pub struct AdeckRcFrameReassembler(FrameReassembler);

fn set_status(out: *mut i32, value: i32) {
    if !out.is_null() {
        // SAFETY: Caller provides a valid writable pointer when non-null.
        unsafe { *out = value };
    }
}

fn cstr_to_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    // SAFETY: Caller passes a valid NUL-terminated C string.
    unsafe { CStr::from_ptr(ptr) }.to_str().ok()
}

fn bytes_from_raw<'a>(ptr: *const u8, len: usize) -> &'a [u8] {
    if len == 0 || ptr.is_null() {
        return &[];
    }
    // SAFETY: Caller passes a valid slice of `len` bytes.
    unsafe { slice::from_raw_parts(ptr, len) }
}

fn into_c_string(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(c) => c.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

fn write_owned_bytes(bytes: Vec<u8>, out_ptr: *mut *mut u8, out_len: *mut usize) {
    let boxed: Box<[u8]> = bytes.into_boxed_slice();
    let len = boxed.len();
    let raw = if len == 0 {
        ptr::null_mut()
    } else {
        Box::into_raw(boxed) as *mut u8
    };
    if !out_ptr.is_null() {
        // SAFETY: Caller provides valid out pointer.
        unsafe { *out_ptr = raw };
    }
    if !out_len.is_null() {
        // SAFETY: Caller provides valid out pointer.
        unsafe { *out_len = len };
    }
}

fn classify_decode_error(err: &impl std::fmt::Display) -> i32 {
    let msg = err.to_string();
    if msg.contains("all-zero") {
        STATUS_ERR_ALL_ZERO_KEY
    } else if msg.contains("expected ") && msg.contains(" bytes") {
        STATUS_ERR_INVALID_KEY_LENGTH
    } else if msg.contains("base64") {
        STATUS_ERR_INVALID_BASE64
    } else {
        STATUS_ERR_OTHER
    }
}

// ---------------------------------------------------------------------------
// Memory deallocation
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        // SAFETY: Pointer came from `CString::into_raw`.
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_bytes_free(ptr: *mut u8, len: usize) {
    if !ptr.is_null() && len > 0 {
        // SAFETY: Pointer and length came from `Box<[u8]>::into_raw`.
        unsafe {
            let slice_ptr = ptr::slice_from_raw_parts_mut(ptr, len);
            drop(Box::from_raw(slice_ptr));
        }
    }
}

// ---------------------------------------------------------------------------
// Keypair, Base64, Fingerprint, TOFU & Policy Helpers
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub extern "C" fn adeck_rc_keypair_generate_json() -> *mut c_char {
    let kp = E2eeKeypair::generate();
    let json = serde_json::json!({
        "secret_key_b64": kp.secret_key_b64(),
        "public_key_b64": kp.public_key_b64(),
        "fingerprint_hex": kp.fingerprint_hex(),
        "short_fingerprint": kp.short_fingerprint(),
    });
    into_c_string(json.to_string())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_keypair_from_secret_json(
    secret_ptr: *const u8,
    secret_len: usize,
    out_status: *mut i32,
) -> *mut c_char {
    if secret_len != 32 || secret_ptr.is_null() {
        set_status(out_status, STATUS_ERR_INVALID_KEY_LENGTH);
        return ptr::null_mut();
    }
    let bytes = bytes_from_raw(secret_ptr, secret_len);
    let mut arr = [0u8; 32];
    arr.copy_from_slice(bytes);
    let kp = E2eeKeypair::from_secret_bytes(arr);
    let json = serde_json::json!({
        "secret_key_b64": kp.secret_key_b64(),
        "public_key_b64": kp.public_key_b64(),
        "fingerprint_hex": kp.fingerprint_hex(),
        "short_fingerprint": kp.short_fingerprint(),
    });
    set_status(out_status, STATUS_OK);
    into_c_string(json.to_string())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_decode_canonical_b64(
    value: *const c_char,
    expected_len_or_zero: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    let Some(s) = cstr_to_str(value) else {
        return STATUS_ERR_INVALID_ARGUMENT;
    };
    let decoded = match decode_canonical_b64(s) {
        Ok(d) => d,
        Err(_) => return STATUS_ERR_INVALID_BASE64,
    };
    if expected_len_or_zero > 0 && decoded.len() != expected_len_or_zero {
        return STATUS_ERR_INVALID_KEY_LENGTH;
    }
    write_owned_bytes(decoded, out_ptr, out_len);
    STATUS_OK
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_decode_public_key_b64(
    value: *const c_char,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    let Some(s) = cstr_to_str(value) else {
        return STATUS_ERR_INVALID_ARGUMENT;
    };
    match decode_public_key_b64(s) {
        Ok(key) => {
            write_owned_bytes(key.to_vec(), out_ptr, out_len);
            STATUS_OK
        }
        Err(err) => classify_decode_error(&err),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_fingerprint_hex(
    pub_ptr: *const u8,
    pub_len: usize,
) -> *mut c_char {
    if pub_len != 32 || pub_ptr.is_null() {
        return ptr::null_mut();
    }
    let mut arr = [0u8; 32];
    arr.copy_from_slice(bytes_from_raw(pub_ptr, 32));
    into_c_string(public_key_fingerprint_hex(&arr))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_short_fingerprint(
    pub_ptr: *const u8,
    pub_len: usize,
) -> *mut c_char {
    if pub_len != 32 || pub_ptr.is_null() {
        return ptr::null_mut();
    }
    let mut arr = [0u8; 32];
    arr.copy_from_slice(bytes_from_raw(pub_ptr, 32));
    into_c_string(public_key_short_fingerprint(&arr))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_evaluate_tofu_pin_json(
    pinned_key_b64_or_null: *const c_char,
    advertised_key_b64: *const c_char,
    out_status: *mut i32,
) -> *mut c_char {
    let pinned = cstr_to_str(pinned_key_b64_or_null);
    let Some(advertised) = cstr_to_str(advertised_key_b64) else {
        set_status(out_status, STATUS_ERR_INVALID_ARGUMENT);
        return ptr::null_mut();
    };
    match evaluate_tofu_pin(pinned, advertised) {
        Ok(decision) => match serde_json::to_string(&decision) {
            Ok(json) => {
                set_status(out_status, STATUS_OK);
                into_c_string(json)
            }
            Err(_) => {
                set_status(out_status, STATUS_ERR_OTHER);
                ptr::null_mut()
            }
        },
        Err(err) => {
            set_status(out_status, classify_decode_error(&err));
            ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_rc_splice_close_code_error(close_code: u16) -> *mut c_char {
    into_c_string(map_splice_close_code(close_code).to_string())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_host_lacks_p2p_e2ee_json(
    capabilities_json_or_null: *const c_char,
) -> bool {
    let Some(raw) = cstr_to_str(capabilities_json_or_null) else {
        return false;
    };
    let Ok(caps) = serde_json::from_str::<Vec<String>>(raw) else {
        return false;
    };
    host_lacks_p2p_e2ee_capability(Some(&caps))
}

// ---------------------------------------------------------------------------
// Client-side E2EE v2 Session
// ---------------------------------------------------------------------------

fn build_context(transport: &str, device_id: String, connection_id: String) -> Option<E2eeV2Context> {
    match transport {
        "relay" => Some(E2eeV2Context::relay(device_id, connection_id)),
        "p2p" => Some(E2eeV2Context::p2p(device_id, connection_id)),
        _ => None,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_new(
    expected_host_pub_b64: *const c_char,
    transport: *const c_char,
    device_id: *const c_char,
    connection_id: *const c_char,
    out_status: *mut i32,
) -> *mut AdeckRcClientE2eeSession {
    let (Some(pub_b64), Some(tr), Some(dev), Some(conn)) = (
        cstr_to_str(expected_host_pub_b64),
        cstr_to_str(transport),
        cstr_to_str(device_id),
        cstr_to_str(connection_id),
    ) else {
        set_status(out_status, STATUS_ERR_INVALID_ARGUMENT);
        return ptr::null_mut();
    };
    let Some(ctx) = build_context(tr, dev.to_string(), conn.to_string()) else {
        set_status(out_status, STATUS_ERR_INVALID_ARGUMENT);
        return ptr::null_mut();
    };
    match ClientE2eeV2Session::initiate(pub_b64, ctx) {
        Ok(session) => {
            set_status(out_status, STATUS_OK);
            Box::into_raw(Box::new(AdeckRcClientE2eeSession(session)))
        }
        Err(err) => {
            set_status(out_status, classify_decode_error(&err));
            ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_new_deterministic(
    expected_host_pub_b64: *const c_char,
    transport: *const c_char,
    device_id: *const c_char,
    connection_id: *const c_char,
    client_secret_ptr: *const u8,
    client_secret_len: usize,
    client_nonce_ptr: *const u8,
    client_nonce_len: usize,
    out_status: *mut i32,
) -> *mut AdeckRcClientE2eeSession {
    let (Some(pub_b64), Some(tr), Some(dev), Some(conn)) = (
        cstr_to_str(expected_host_pub_b64),
        cstr_to_str(transport),
        cstr_to_str(device_id),
        cstr_to_str(connection_id),
    ) else {
        set_status(out_status, STATUS_ERR_INVALID_ARGUMENT);
        return ptr::null_mut();
    };
    if client_secret_len != 32
        || client_secret_ptr.is_null()
        || client_nonce_len != 32
        || client_nonce_ptr.is_null()
    {
        set_status(out_status, STATUS_ERR_INVALID_KEY_LENGTH);
        return ptr::null_mut();
    }
    let Some(ctx) = build_context(tr, dev.to_string(), conn.to_string()) else {
        set_status(out_status, STATUS_ERR_INVALID_ARGUMENT);
        return ptr::null_mut();
    };
    let mut secret = [0u8; 32];
    secret.copy_from_slice(bytes_from_raw(client_secret_ptr, 32));
    let mut nonce = [0u8; 32];
    nonce.copy_from_slice(bytes_from_raw(client_nonce_ptr, 32));
    let kp = E2eeKeypair::from_secret_bytes(secret);

    match ClientE2eeV2Session::initiate_deterministic(pub_b64, ctx, kp, nonce) {
        Ok(session) => {
            set_status(out_status, STATUS_OK);
            Box::into_raw(Box::new(AdeckRcClientE2eeSession(session)))
        }
        Err(err) => {
            set_status(out_status, classify_decode_error(&err));
            ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_free(session: *mut AdeckRcClientE2eeSession) {
    if !session.is_null() {
        // SAFETY: Pointer came from `Box::into_raw`.
        unsafe {
            drop(Box::from_raw(session));
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_hello_json(
    session: *const AdeckRcClientE2eeSession,
) -> *mut c_char {
    if session.is_null() {
        return ptr::null_mut();
    }
    // SAFETY: Caller passes valid session pointer.
    let s = unsafe { &(*session).0 };
    match serde_json::to_string(&s.hello) {
        Ok(json) => into_c_string(json),
        Err(_) => ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_accept_ready_json(
    session: *mut AdeckRcClientE2eeSession,
    ready_json: *const c_char,
    out_mismatch_json_or_null: *mut *mut c_char,
) -> i32 {
    if !out_mismatch_json_or_null.is_null() {
        // SAFETY: Caller provides valid out pointer.
        unsafe { *out_mismatch_json_or_null = ptr::null_mut() };
    }
    if session.is_null() {
        return STATUS_ERR_INVALID_ARGUMENT;
    }
    let Some(raw) = cstr_to_str(ready_json) else {
        return STATUS_ERR_INVALID_ARGUMENT;
    };
    let Ok(ready) = serde_json::from_str::<E2eeV2Ready>(raw) else {
        return STATUS_ERR_INVALID_HANDSHAKE;
    };
    // SAFETY: Caller passes valid mutable session pointer.
    let s = unsafe { &mut (*session).0 };
    match s.accept_ready(&ready) {
        ClientReadyVerdict::Accepted => STATUS_OK,
        ClientReadyVerdict::HostKeyMismatch => {
            if !out_mismatch_json_or_null.is_null() {
                let pinned_fp = public_key_short_fingerprint(s.pinned_host_public_key());
                let received_fp = decode_public_key_b64(&ready.host_public_key_b64)
                    .map(|raw| public_key_short_fingerprint(&raw))
                    .unwrap_or_else(|_| "unknown".to_string());
                let payload = serde_json::json!({
                    "pinned_fingerprint": pinned_fp,
                    "received_fingerprint": received_fp,
                    "received_public_key_b64": ready.host_public_key_b64,
                });
                // SAFETY: Caller provides valid out pointer.
                unsafe { *out_mismatch_json_or_null = into_c_string(payload.to_string()) };
            }
            STATUS_ERR_HOST_KEY_MISMATCH
        }
        ClientReadyVerdict::Unexpected => STATUS_ERR_INVALID_HANDSHAKE,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_transcript_hash_b64(
    session: *const AdeckRcClientE2eeSession,
) -> *mut c_char {
    if session.is_null() {
        return ptr::null_mut();
    }
    // SAFETY: Caller passes valid session pointer.
    let s = unsafe { &(*session).0 };
    match s.transcript_hash_b64() {
        Some(hash) => into_c_string(hash.to_string()),
        None => ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_seal_confirm_text(
    session: *mut AdeckRcClientE2eeSession,
    out_status: *mut i32,
) -> *mut c_char {
    if session.is_null() {
        set_status(out_status, STATUS_ERR_INVALID_ARGUMENT);
        return ptr::null_mut();
    }
    // SAFETY: Caller passes valid mutable session pointer.
    let s = unsafe { &mut (*session).0 };
    match s.seal_confirm_text() {
        Ok(ct) => {
            set_status(out_status, STATUS_OK);
            into_c_string(ct)
        }
        Err(_) => {
            set_status(out_status, STATUS_ERR_SESSION_NOT_READY);
            ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_verify_confirmed_text(
    session: *mut AdeckRcClientE2eeSession,
    confirmed_b64: *const c_char,
) -> i32 {
    if session.is_null() {
        return STATUS_ERR_INVALID_ARGUMENT;
    }
    let Some(frame) = cstr_to_str(confirmed_b64) else {
        return STATUS_ERR_INVALID_ARGUMENT;
    };
    // SAFETY: Caller passes valid mutable session pointer.
    let s = unsafe { &mut (*session).0 };
    if s.transcript_hash_b64().is_none() {
        return STATUS_ERR_SESSION_NOT_READY;
    }
    match s.verify_confirmed_text(frame) {
        Ok(()) => STATUS_OK,
        Err(_) => STATUS_ERR_AUTH_FAILED,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_is_confirmed(
    session: *const AdeckRcClientE2eeSession,
) -> bool {
    if session.is_null() {
        return false;
    }
    // SAFETY: Caller passes valid session pointer.
    unsafe { (*session).0.is_confirmed() }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_exceeded_decrypt_failures(
    session: *const AdeckRcClientE2eeSession,
) -> bool {
    if session.is_null() {
        return false;
    }
    // SAFETY: Caller passes valid session pointer.
    unsafe { (*session).0.exceeded_decrypt_failures() }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_seal_text(
    session: *mut AdeckRcClientE2eeSession,
    plaintext: *const c_char,
    out_status: *mut i32,
) -> *mut c_char {
    if session.is_null() {
        set_status(out_status, STATUS_ERR_INVALID_ARGUMENT);
        return ptr::null_mut();
    }
    let Some(pt) = cstr_to_str(plaintext) else {
        set_status(out_status, STATUS_ERR_INVALID_ARGUMENT);
        return ptr::null_mut();
    };
    // SAFETY: Caller passes valid mutable session pointer.
    let s = unsafe { &mut (*session).0 };
    match s.seal_text(pt) {
        Ok(ct) => {
            set_status(out_status, STATUS_OK);
            into_c_string(ct)
        }
        Err(_) => {
            set_status(out_status, STATUS_ERR_SESSION_NOT_READY);
            ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_seal_binary(
    session: *mut AdeckRcClientE2eeSession,
    plaintext_ptr: *const u8,
    plaintext_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if session.is_null() {
        return STATUS_ERR_INVALID_ARGUMENT;
    }
    let pt = bytes_from_raw(plaintext_ptr, plaintext_len);
    // SAFETY: Caller passes valid mutable session pointer.
    let s = unsafe { &mut (*session).0 };
    match s.seal_binary(pt) {
        Ok(ct) => {
            write_owned_bytes(ct, out_ptr, out_len);
            STATUS_OK
        }
        Err(_) => STATUS_ERR_SESSION_NOT_READY,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_open_text(
    session: *mut AdeckRcClientE2eeSession,
    frame_b64: *const c_char,
    out_status: *mut i32,
) -> *mut c_char {
    if session.is_null() {
        set_status(out_status, STATUS_ERR_INVALID_ARGUMENT);
        return ptr::null_mut();
    }
    let Some(ct) = cstr_to_str(frame_b64) else {
        set_status(out_status, STATUS_ERR_INVALID_ARGUMENT);
        return ptr::null_mut();
    };
    // SAFETY: Caller passes valid mutable session pointer.
    let s = unsafe { &mut (*session).0 };
    match s.open_text(ct) {
        Ok(pt) => {
            set_status(out_status, STATUS_OK);
            into_c_string(pt)
        }
        Err(err) => {
            let msg = err.to_string();
            let status = if msg.contains("base64") {
                STATUS_ERR_INVALID_BASE64
            } else if msg.contains("ready not accepted") {
                STATUS_ERR_SESSION_NOT_READY
            } else {
                STATUS_ERR_AUTH_FAILED
            };
            set_status(out_status, status);
            ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_client_e2ee_open_binary(
    session: *mut AdeckRcClientE2eeSession,
    frame_ptr: *const u8,
    frame_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if session.is_null() {
        return STATUS_ERR_INVALID_ARGUMENT;
    }
    let frame = bytes_from_raw(frame_ptr, frame_len);
    // SAFETY: Caller passes valid mutable session pointer.
    let s = unsafe { &mut (*session).0 };
    match s.open_binary(frame) {
        Ok(pt) => {
            write_owned_bytes(pt, out_ptr, out_len);
            STATUS_OK
        }
        Err(err) => {
            if err.to_string().contains("ready not accepted") {
                STATUS_ERR_SESSION_NOT_READY
            } else {
                STATUS_ERR_AUTH_FAILED
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Client-side P2P E2EE v2 DataChannel Codec
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_p2p_client_new(
    expected_host_pub_b64: *const c_char,
    device_id: *const c_char,
    connection_id: *const c_char,
    out_status: *mut i32,
) -> *mut AdeckRcP2pClientCodec {
    let (Some(pub_b64), Some(dev), Some(conn)) = (
        cstr_to_str(expected_host_pub_b64),
        cstr_to_str(device_id),
        cstr_to_str(connection_id),
    ) else {
        set_status(out_status, STATUS_ERR_INVALID_ARGUMENT);
        return ptr::null_mut();
    };
    match P2pClientE2eeCodec::new(pub_b64, dev.to_string(), conn.to_string()) {
        Ok(codec) => {
            set_status(out_status, STATUS_OK);
            Box::into_raw(Box::new(AdeckRcP2pClientCodec(codec)))
        }
        Err(err) => {
            set_status(out_status, classify_decode_error(&err));
            ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_p2p_client_free(codec: *mut AdeckRcP2pClientCodec) {
    if !codec.is_null() {
        // SAFETY: Pointer came from `Box::into_raw`.
        unsafe {
            drop(Box::from_raw(codec));
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_p2p_client_hello_bytes(
    codec: *const AdeckRcP2pClientCodec,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if codec.is_null() {
        return STATUS_ERR_INVALID_ARGUMENT;
    }
    // SAFETY: Caller passes valid codec pointer.
    let c = unsafe { &(*codec).0 };
    write_owned_bytes(c.hello_json_bytes().to_vec(), out_ptr, out_len);
    STATUS_OK
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_p2p_client_is_ready(codec: *const AdeckRcP2pClientCodec) -> bool {
    if codec.is_null() {
        return false;
    }
    // SAFETY: Caller passes valid codec pointer.
    unsafe { (*codec).0.is_ready() }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_p2p_client_handle_incoming(
    codec: *mut AdeckRcP2pClientCodec,
    data_ptr: *const u8,
    data_len: usize,
    out_event_tag: *mut i32,
    out_bytes_ptr: *mut *mut u8,
    out_bytes_len: *mut usize,
    out_mismatch_json_or_null: *mut *mut c_char,
) -> i32 {
    if !out_bytes_ptr.is_null() {
        unsafe { *out_bytes_ptr = ptr::null_mut() };
    }
    if !out_bytes_len.is_null() {
        unsafe { *out_bytes_len = 0 };
    }
    if !out_mismatch_json_or_null.is_null() {
        unsafe { *out_mismatch_json_or_null = ptr::null_mut() };
    }
    if codec.is_null() {
        return STATUS_ERR_INVALID_ARGUMENT;
    }
    let data = bytes_from_raw(data_ptr, data_len);
    // SAFETY: Caller passes valid mutable codec pointer.
    let c = unsafe { &mut (*codec).0 };
    match c.handle_incoming(data) {
        Ok(P2pClientIncoming::SendConfirm(bytes)) => {
            set_status(out_event_tag, P2P_EVENT_SEND_CONFIRM);
            write_owned_bytes(bytes, out_bytes_ptr, out_bytes_len);
            STATUS_OK
        }
        Ok(P2pClientIncoming::Confirmed) => {
            set_status(out_event_tag, P2P_EVENT_CONFIRMED);
            STATUS_OK
        }
        Ok(P2pClientIncoming::Plaintext(bytes)) => {
            set_status(out_event_tag, P2P_EVENT_PLAINTEXT);
            write_owned_bytes(bytes, out_bytes_ptr, out_bytes_len);
            STATUS_OK
        }
        Ok(P2pClientIncoming::HostKeyMismatch {
            pinned_fingerprint,
            received_fingerprint,
            received_public_key_b64,
        }) => {
            set_status(out_event_tag, P2P_EVENT_HOST_KEY_MISMATCH);
            if !out_mismatch_json_or_null.is_null() {
                let payload = serde_json::json!({
                    "pinned_fingerprint": pinned_fingerprint,
                    "received_fingerprint": received_fingerprint,
                    "received_public_key_b64": received_public_key_b64,
                });
                unsafe { *out_mismatch_json_or_null = into_c_string(payload.to_string()) };
            }
            STATUS_OK
        }
        Ok(P2pClientIncoming::DecryptWarning) => {
            set_status(out_event_tag, P2P_EVENT_DECRYPT_WARNING);
            STATUS_OK
        }
        Err(_) => {
            if c.is_ready() {
                STATUS_ERR_AUTH_FAILED
            } else {
                STATUS_ERR_INVALID_HANDSHAKE
            }
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_p2p_client_seal_outbound(
    codec: *mut AdeckRcP2pClientCodec,
    plaintext_ptr: *const u8,
    plaintext_len: usize,
    max_wire_bytes: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if codec.is_null() {
        return STATUS_ERR_INVALID_ARGUMENT;
    }
    let pt = bytes_from_raw(plaintext_ptr, plaintext_len);
    // SAFETY: Caller passes valid mutable codec pointer.
    let c = unsafe { &mut (*codec).0 };
    match c.seal_outbound(pt, max_wire_bytes) {
        Ok(sealed) => {
            write_owned_bytes(sealed, out_ptr, out_len);
            STATUS_OK
        }
        Err(err) => {
            if err.to_string().contains("not ready") {
                STATUS_ERR_SESSION_NOT_READY
            } else {
                STATUS_ERR_INVALID_HANDSHAKE
            }
        }
    }
}

// ---------------------------------------------------------------------------
// WebRTC DataChannel Frame Reassembler
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub extern "C" fn adeck_rc_frame_reassembler_new(
    max_wire_frame_bytes: usize,
) -> *mut AdeckRcFrameReassembler {
    Box::into_raw(Box::new(AdeckRcFrameReassembler(
        FrameReassembler::new_with_limit(max_wire_frame_bytes),
    )))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_frame_reassembler_free(
    reassembler: *mut AdeckRcFrameReassembler,
) {
    if !reassembler.is_null() {
        // SAFETY: Pointer came from `Box::into_raw`.
        unsafe {
            drop(Box::from_raw(reassembler));
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_frame_reassembler_push(
    reassembler: *mut AdeckRcFrameReassembler,
    data_ptr: *const u8,
    data_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if !out_ptr.is_null() {
        unsafe { *out_ptr = ptr::null_mut() };
    }
    if !out_len.is_null() {
        unsafe { *out_len = 0 };
    }
    if reassembler.is_null() {
        return REASSEMBLE_ERROR;
    }
    let chunk = bytes_from_raw(data_ptr, data_len);
    // SAFETY: Caller passes valid mutable reassembler pointer.
    let r = unsafe { &mut (*reassembler).0 };
    match r.push(chunk) {
        Ok(None) => REASSEMBLE_NEED_MORE,
        Ok(Some(complete)) => {
            write_owned_bytes(complete, out_ptr, out_len);
            REASSEMBLE_COMPLETE
        }
        Err(_) => REASSEMBLE_ERROR,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_frame_reassembler_reset_and_close(
    reassembler: *mut AdeckRcFrameReassembler,
) {
    if !reassembler.is_null() {
        // SAFETY: Caller passes valid mutable reassembler pointer.
        unsafe { (*reassembler).0.reset_and_close() };
    }
}

// ---------------------------------------------------------------------------
// Terminal Title & Presentation Resolver
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_resolve_terminal_title(
    title_override_or_null: *const c_char,
    agent_title_or_null: *const c_char,
    surface_title: *const c_char,
    working_directory_or_null: *const c_char,
    remote_host_or_null: *const c_char,
    fallback_title: *const c_char,
) -> *mut c_char {
    let resolved = resolve_terminal_title(
        cstr_to_str(title_override_or_null),
        cstr_to_str(agent_title_or_null),
        cstr_to_str(surface_title).unwrap_or(""),
        cstr_to_str(working_directory_or_null),
        cstr_to_str(remote_host_or_null),
        cstr_to_str(fallback_title).unwrap_or("Terminal"),
    );
    into_c_string(resolved)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_resolve_terminal_presentation_json(
    name: *const c_char,
    cwd_or_null: *const c_char,
    agent_name_or_null: *const c_char,
    remote_host_or_null: *const c_char,
    matching_agent_title_or_null: *const c_char,
    matching_agent_cwd_or_null: *const c_char,
    matching_agent_display_name_or_null: *const c_char,
    has_matching_agent: bool,
    device_name: *const c_char,
    fallback_title: *const c_char,
) -> *mut c_char {
    let pres = resolve_terminal_presentation(
        cstr_to_str(name).unwrap_or(""),
        cstr_to_str(cwd_or_null),
        cstr_to_str(agent_name_or_null),
        cstr_to_str(remote_host_or_null),
        cstr_to_str(matching_agent_title_or_null),
        cstr_to_str(matching_agent_cwd_or_null),
        cstr_to_str(matching_agent_display_name_or_null),
        has_matching_agent,
        cstr_to_str(device_name).unwrap_or(""),
        cstr_to_str(fallback_title).unwrap_or("Terminal"),
    );
    match serde_json::to_string(&pres) {
        Ok(json) => into_c_string(json),
        Err(_) => ptr::null_mut(),
    }
}

// ---------------------------------------------------------------------------
// Control-Socket Heartbeat Watchdog
// ---------------------------------------------------------------------------

#[unsafe(no_mangle)]
pub extern "C" fn adeck_rc_evaluate_socket_heartbeat(
    now_sec: f64,
    opened_at_sec: f64,
    last_pong_sec: f64,
    last_activity_sec: f64,
    last_tick_sec: f64,
    probe_grace_until_sec: f64,
    has_pong: bool,
    tick_index: i64,
) -> i32 {
    evaluate_socket_heartbeat(
        now_sec,
        opened_at_sec,
        last_pong_sec,
        last_activity_sec,
        last_tick_sec,
        probe_grace_until_sec,
        has_pong,
        tick_index,
    ) as i32
}

// ---------------------------------------------------------------------------
// Cross-Platform Floating Guidance Bubble Engine
// ---------------------------------------------------------------------------

pub struct AdeckRcBubbleEngine(std::sync::Mutex<adeck_protocol::floating_bubble::BubbleEngine>);

/// Creates a new floating bubble engine for `platform` (`"ios"`, `"macos"`, etc.).
///
/// # Safety
/// `platform` and `state_json_or_null` (if non-null) must be valid NUL-terminated UTF-8 strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_bubble_engine_new(
    platform: *const c_char,
    state_json_or_null: *const c_char,
    wall_clock_epoch_ms: i64,
) -> *mut AdeckRcBubbleEngine {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let parsed_platform = cstr_to_str(platform)
            .and_then(adeck_protocol::floating_bubble::BubblePlatform::parse)
            .unwrap_or(adeck_protocol::floating_bubble::BubblePlatform::Ios);
        let engine = adeck_protocol::floating_bubble::BubbleEngine::new(
            parsed_platform,
            cstr_to_str(state_json_or_null),
            wall_clock_epoch_ms,
        );
        Box::into_raw(Box::new(AdeckRcBubbleEngine(std::sync::Mutex::new(engine))))
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Frees an `AdeckRcBubbleEngine` returned by `adeck_rc_bubble_engine_new`.
///
/// # Safety
/// `engine` must be null or a live pointer returned by `adeck_rc_bubble_engine_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_bubble_engine_free(engine: *mut AdeckRcBubbleEngine) {
    if engine.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        // SAFETY: Non-null pointer allocated via `Box::into_raw` in `adeck_rc_bubble_engine_new`.
        drop(unsafe { Box::from_raw(engine) });
    }));
}

/// Returns the JSON array of registered bubble descriptors for this engine's platform.
///
/// # Safety
/// `engine` must be a valid pointer returned by `adeck_rc_bubble_engine_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_bubble_engine_catalog_json(
    engine: *const AdeckRcBubbleEngine,
) -> *mut c_char {
    if engine.is_null() {
        return ptr::null_mut();
    }
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        // SAFETY: Checked non-null; mutex synchronizes access.
        let guard = unsafe { &*engine }
            .0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        serde_json::to_string(guard.catalog())
            .map(into_c_string)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Evaluates `context_json` and returns a JSON-encoded `BubbleEvalOutcome`.
///
/// # Safety
/// `engine` must be a valid pointer and `context_json` a valid NUL-terminated UTF-8 JSON string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_bubble_engine_evaluate_json(
    engine: *const AdeckRcBubbleEngine,
    context_json: *const c_char,
    now_ms: u64,
    wall_clock_epoch_ms: i64,
) -> *mut c_char {
    if engine.is_null() {
        return ptr::null_mut();
    }
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let Some(raw) = cstr_to_str(context_json) else {
            return ptr::null_mut();
        };
        let Ok(ctx) = serde_json::from_str::<adeck_protocol::floating_bubble::BubbleContext>(raw)
        else {
            return ptr::null_mut();
        };
        // SAFETY: Checked non-null; mutex synchronizes mutable access.
        let mut guard = unsafe { &*engine }
            .0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let outcome = guard.evaluate(&ctx, now_ms, wall_clock_epoch_ms);
        serde_json::to_string(&outcome)
            .map(into_c_string)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Checks whether an immediate P0 bubble can be shown on `active_surface`.
///
/// # Safety
/// `engine` must be valid; `bubble_id` and `active_surface` must be NUL-terminated UTF-8 strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_bubble_engine_can_show_immediate_p0(
    engine: *const AdeckRcBubbleEngine,
    bubble_id: *const c_char,
    active_surface: *const c_char,
    now_ms: u64,
) -> bool {
    if engine.is_null() {
        return false;
    }
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let Some(id) = cstr_to_str(bubble_id) else {
            return false;
        };
        let Some(surface) = cstr_to_str(active_surface)
            .and_then(adeck_protocol::floating_bubble::BubbleActiveSurface::parse)
        else {
            return false;
        };
        // SAFETY: Checked non-null; mutex synchronizes access.
        let guard = unsafe { &*engine }
            .0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        guard.can_show_immediate_p0(id, surface, now_ms)
    }));
    result.unwrap_or(false)
}

/// Applies a JSON-encoded `BubbleAction` and returns a JSON-encoded `BubbleActionOutcome`.
///
/// # Safety
/// `engine` must be valid; `action_json` must be a valid NUL-terminated UTF-8 JSON string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_bubble_engine_apply_action_json(
    engine: *const AdeckRcBubbleEngine,
    action_json: *const c_char,
    now_ms: u64,
) -> *mut c_char {
    if engine.is_null() {
        return ptr::null_mut();
    }
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let Some(raw) = cstr_to_str(action_json) else {
            return ptr::null_mut();
        };
        let Ok(action) = serde_json::from_str::<adeck_protocol::floating_bubble::BubbleAction>(raw)
        else {
            return ptr::null_mut();
        };
        // SAFETY: Checked non-null; mutex synchronizes mutable access.
        let mut guard = unsafe { &*engine }
            .0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let outcome = guard.apply_action(action, now_ms);
        serde_json::to_string(&outcome)
            .map(into_c_string)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Exports the engine's current `BubblePersistentState` JSON snapshot.
///
/// # Safety
/// `engine` must be a valid pointer returned by `adeck_rc_bubble_engine_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_rc_bubble_engine_export_state_json(
    engine: *const AdeckRcBubbleEngine,
) -> *mut c_char {
    if engine.is_null() {
        return ptr::null_mut();
    }
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        // SAFETY: Checked non-null; mutex synchronizes access.
        let guard = unsafe { &*engine }
            .0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        into_c_string(guard.export_state_json())
    }));
    result.unwrap_or(ptr::null_mut())
}

#[cfg(test)]
mod tests {
    use super::*;
    use adeck_protocol::e2ee::HostE2eeV2Session;

    #[test]
    fn ffi_ios_bubble_engine_round_trip() {
        let platform = CString::new("ios").unwrap();
        let engine = unsafe {
            adeck_rc_bubble_engine_new(platform.as_ptr(), ptr::null(), 1_700_000_000_000)
        };
        assert!(!engine.is_null());
        let catalog_ptr = unsafe { adeck_rc_bubble_engine_catalog_json(engine) };
        assert!(!catalog_ptr.is_null());
        let catalog = unsafe { CStr::from_ptr(catalog_ptr) }.to_str().unwrap();
        assert!(catalog.contains("account_sign_in"));
        unsafe {
            adeck_rc_string_free(catalog_ptr);
            adeck_rc_bubble_engine_free(engine);
        }
    }

    #[test]
    fn ffi_client_session_and_reassembler_round_trip() {
        let host_kp = E2eeKeypair::from_secret_bytes([0x55; 32]);
        let host_pub = CString::new(host_kp.public_key_b64()).unwrap();
        let transport = CString::new("relay").unwrap();
        let dev = CString::new("dev-ffi").unwrap();
        let conn = CString::new("conn-ffi").unwrap();
        let mut status = -1;

        unsafe {
            let sess = adeck_rc_client_e2ee_new(
                host_pub.as_ptr(),
                transport.as_ptr(),
                dev.as_ptr(),
                conn.as_ptr(),
                &mut status,
            );
            assert_eq!(status, STATUS_OK);
            assert!(!sess.is_null());

            let hello_ptr = adeck_rc_client_e2ee_hello_json(sess);
            assert!(!hello_ptr.is_null());
            let hello_str = CStr::from_ptr(hello_ptr).to_str().unwrap().to_string();
            adeck_rc_string_free(hello_ptr);

            let hello: adeck_protocol::e2ee::E2eeV2Hello =
                serde_json::from_str(&hello_str).unwrap();
            let mut host = HostE2eeV2Session::accept_hello(
                &hello,
                &host_kp,
                &E2eeV2Context::relay("dev-ffi", "conn-ffi"),
            )
            .unwrap();
            let ready_c = CString::new(serde_json::to_string(&host.ready).unwrap()).unwrap();
            let mut mismatch_ptr: *mut c_char = ptr::null_mut();
            let accept_status = adeck_rc_client_e2ee_accept_ready_json(
                sess,
                ready_c.as_ptr(),
                &mut mismatch_ptr,
            );
            assert_eq!(accept_status, STATUS_OK);
            assert!(mismatch_ptr.is_null());

            let confirm_ptr = adeck_rc_client_e2ee_seal_confirm_text(sess, &mut status);
            assert_eq!(status, STATUS_OK);
            let confirm_str = CStr::from_ptr(confirm_ptr).to_str().unwrap().to_string();
            adeck_rc_string_free(confirm_ptr);

            let confirmed = host.verify_confirm_text(&confirm_str).unwrap();
            let confirmed_c = CString::new(confirmed).unwrap();
            assert_eq!(
                adeck_rc_client_e2ee_verify_confirmed_text(sess, confirmed_c.as_ptr()),
                STATUS_OK
            );
            assert!(adeck_rc_client_e2ee_is_confirmed(sess));

            adeck_rc_client_e2ee_free(sess);

            // Reassembler round-trip
            let reassembler = adeck_rc_frame_reassembler_new(2 * 1024 * 1024);
            let header = (5u32).to_be_bytes();
            let mut out_ptr: *mut u8 = ptr::null_mut();
            let mut out_len: usize = 0;
            assert_eq!(
                adeck_rc_frame_reassembler_push(
                    reassembler,
                    header.as_ptr(),
                    header.len(),
                    &mut out_ptr,
                    &mut out_len
                ),
                REASSEMBLE_NEED_MORE
            );
            let body = b"hello";
            assert_eq!(
                adeck_rc_frame_reassembler_push(
                    reassembler,
                    body.as_ptr(),
                    body.len(),
                    &mut out_ptr,
                    &mut out_len
                ),
                REASSEMBLE_COMPLETE
            );
            assert_eq!(slice::from_raw_parts(out_ptr, out_len), b"hello");
            adeck_rc_bytes_free(out_ptr, out_len);
            adeck_rc_frame_reassembler_free(reassembler);
        }
    }
}
