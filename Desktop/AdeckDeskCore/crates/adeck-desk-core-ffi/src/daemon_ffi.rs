//! C99 ABI exports for the unified `AdeckDaemon` path resolver, live endpoint
//! loader, HTTP/1.1 loopback TCP + UDS client, and SSE stream engine.

use std::collections::HashMap;
use std::ffi::{CString, c_char, c_void};
use std::path::{Path, PathBuf};
use std::time::Duration;

use adeck_desk_core::{
    AdeckDaemonClient, AdeckDaemonEndpoint, DaemonClientError, decode_chunked_body,
    parse_http_headers, resolve_daemon_paths,
};

use crate::{AdeckDeskCancelToken, cstr_to_str, into_c_string, write_out_error};

const STATUS_OK: i32 = 0;
const STATUS_CANCELLED: i32 = 1;
const STATUS_UNAVAILABLE: i32 = 4;
const STATUS_TIMEOUT: i32 = 5;
const STATUS_HTTP_ERROR: i32 = 7;
const STATUS_OTHER: i32 = -1;

pub struct AdeckDeskDaemonClient {
    inner: AdeckDaemonClient,
}

pub type SseEventCbFn = Option<
    unsafe extern "C" fn(
        seq: i64,
        event_type: *const c_char,
        raw_json: *const c_char,
        ctx: *mut c_void,
    ),
>;

fn status_for_daemon_error(err: &DaemonClientError) -> i32 {
    match err {
        DaemonClientError::Cancelled => STATUS_CANCELLED,
        DaemonClientError::Timeout => STATUS_TIMEOUT,
        DaemonClientError::Unavailable(_) => STATUS_UNAVAILABLE,
        DaemonClientError::Http { .. } => STATUS_HTTP_ERROR,
        _ => STATUS_OTHER,
    }
}

// MARK: - Daemon Path & Endpoint Helpers

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_daemon_resolve_paths_json(
    home_dir: *const c_char,
    is_debug: bool,
    uid: u32,
    env_json_or_null: *const c_char,
) -> *mut c_char {
    let home = cstr_to_str(home_dir).unwrap_or("");
    let env: HashMap<String, String> = cstr_to_str(env_json_or_null)
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or_default();
    let paths = resolve_daemon_paths(home, is_debug, uid, &env);
    into_c_string(serde_json::to_string(&paths).unwrap_or_else(|_| "{}".to_string()))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_daemon_load_live_endpoint_json(
    endpoint_file: *const c_char,
    expected_data_dir_or_null: *const c_char,
) -> *mut c_char {
    let Some(file_str) = cstr_to_str(endpoint_file) else {
        return std::ptr::null_mut();
    };
    let expected = cstr_to_str(expected_data_dir_or_null).map(Path::new);
    match AdeckDaemonEndpoint::load_live(Path::new(file_str), expected) {
        Some(ep) => into_c_string(serde_json::to_string(&ep).unwrap_or_default()),
        None => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_daemon_parse_http_headers_json(
    header_data: *const u8,
    len: usize,
) -> *mut c_char {
    if header_data.is_null() || len == 0 {
        return std::ptr::null_mut();
    }
    let slice = unsafe { std::slice::from_raw_parts(header_data, len) };
    match parse_http_headers(slice) {
        Ok(h) => {
            let val = serde_json::json!({
                "status_code": h.status_code,
                "is_chunked": h.is_chunked,
                "content_length": h.content_length,
                "etag": h.etag,
            });
            into_c_string(val.to_string())
        }
        Err(_) => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_daemon_decode_chunked_body(
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> bool {
    if raw_ptr.is_null() || out_ptr.is_null() || out_len.is_null() {
        return false;
    }
    let slice = unsafe { std::slice::from_raw_parts(raw_ptr, raw_len) };
    match decode_chunked_body(slice) {
        Ok(decoded) => {
            let n = decoded.len();
            if n == 0 {
                unsafe {
                    *out_ptr = std::ptr::null_mut();
                    *out_len = 0;
                }
            } else {
                let boxed = decoded.into_boxed_slice();
                let ptr = Box::into_raw(boxed) as *mut u8;
                unsafe {
                    *out_ptr = ptr;
                    *out_len = n;
                }
            }
            true
        }
        Err(_) => false,
    }
}

// MARK: - Unified Daemon Client Lifecycle & RPC / SSE

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_daemon_client_new(
    endpoint_file_or_null: *const c_char,
    expected_data_dir_or_null: *const c_char,
    socket_path_or_null: *const c_char,
) -> *mut AdeckDeskDaemonClient {
    let ep_file = cstr_to_str(endpoint_file_or_null).map(PathBuf::from);
    let data_dir = cstr_to_str(expected_data_dir_or_null).map(PathBuf::from);
    let sock = cstr_to_str(socket_path_or_null).map(PathBuf::from);
    Box::into_raw(Box::new(AdeckDeskDaemonClient {
        inner: AdeckDaemonClient::new(ep_file, data_dir, sock),
    }))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_daemon_client_free(client: *mut AdeckDeskDaemonClient) {
    if !client.is_null() {
        unsafe {
            drop(Box::from_raw(client));
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_daemon_client_invalidate_cache(
    client: *const AdeckDeskDaemonClient,
) {
    if let Some(c) = unsafe { client.as_ref() } {
        c.inner.invalidate_endpoint_cache();
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_daemon_client_resolve_endpoint_json(
    client: *const AdeckDeskDaemonClient,
) -> *mut c_char {
    let Some(c) = (unsafe { client.as_ref() }) else {
        return std::ptr::null_mut();
    };
    match c.inner.resolve_live_endpoint() {
        Some(ep) => into_c_string(serde_json::to_string(&ep).unwrap_or_default()),
        None => std::ptr::null_mut(),
    }
}

/// Executes an HTTP/1.1 request against `AdeckDaemon` (loopback TCP preferred,
/// UDS fallback). Returns `ADECK_DESK_OK` (0) for 2xx or 304 responses; returns
/// `ADECK_DESK_ERR_HTTP` (7) with `out_http_status`, `out_error`, and optional
/// `out_error_code` for non-2xx responses.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn adeck_desk_daemon_client_request(
    client: *const AdeckDeskDaemonClient,
    method: *const c_char,
    path: *const c_char,
    headers_json_or_null: *const c_char,
    body_ptr_or_null: *const u8,
    body_len: usize,
    timeout_ms: u64,
    retry_on_transport_reset: bool,
    cancel_token_or_null: *const AdeckDeskCancelToken,
    endpoint_override_json_or_null: *const c_char,
    out_http_status: *mut i32,
    out_etag: *mut *mut c_char,
    out_body_ptr: *mut *mut u8,
    out_body_len: *mut usize,
    out_error_code: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let (Some(client), Some(method_str), Some(path_str)) = (
        unsafe { client.as_ref() },
        cstr_to_str(method),
        cstr_to_str(path),
    ) else {
        unsafe { write_out_error(out_error, "invalid arguments") };
        return STATUS_OTHER;
    };

    let extra_headers: Vec<(String, String)> = cstr_to_str(headers_json_or_null)
        .and_then(|s| serde_json::from_str::<HashMap<String, String>>(s).ok())
        .map(|m| m.into_iter().collect())
        .unwrap_or_default();

    let body: Option<&[u8]> = if !body_ptr_or_null.is_null() {
        Some(unsafe { std::slice::from_raw_parts(body_ptr_or_null, body_len) })
    } else {
        None
    };

    let endpoint_override: Option<AdeckDaemonEndpoint> =
        cstr_to_str(endpoint_override_json_or_null).and_then(|s| serde_json::from_str(s).ok());

    let cancel_flag = unsafe { cancel_token_or_null.as_ref() }.map(|t| &t.flag);
    let timeout = Duration::from_millis(timeout_ms.max(50));

    match client.inner.request(
        method_str,
        path_str,
        &extra_headers,
        body,
        timeout,
        cancel_flag,
        retry_on_transport_reset,
        endpoint_override.as_ref(),
    ) {
        Ok(resp) => {
            if !out_http_status.is_null() {
                unsafe { *out_http_status = resp.status_code as i32 };
            }
            if !out_etag.is_null() {
                unsafe {
                    *out_etag = resp
                        .etag
                        .map(into_c_string)
                        .unwrap_or(std::ptr::null_mut());
                }
            }
            if !out_body_ptr.is_null() && !out_body_len.is_null() {
                let n = resp.body.len();
                if n == 0 {
                    unsafe {
                        *out_body_ptr = std::ptr::null_mut();
                        *out_body_len = 0;
                    }
                } else {
                    let boxed = resp.body.into_boxed_slice();
                    let ptr = Box::into_raw(boxed) as *mut u8;
                    unsafe {
                        *out_body_ptr = ptr;
                        *out_body_len = n;
                    }
                }
            }
            STATUS_OK
        }
        Err(err) => {
            if let DaemonClientError::Http {
                status_code,
                ref message,
                ref code,
            } = err
            {
                if !out_http_status.is_null() {
                    unsafe { *out_http_status = status_code as i32 };
                }
                if !out_error_code.is_null() {
                    unsafe {
                        *out_error_code = code
                            .as_deref()
                            .map(into_c_string)
                            .unwrap_or(std::ptr::null_mut());
                    }
                }
                unsafe { write_out_error(out_error, message.clone()) };
                return STATUS_HTTP_ERROR;
            }
            let code = status_for_daemon_error(&err);
            unsafe { write_out_error(out_error, err.to_string()) };
            code
        }
    }
}

/// Streams SSE events (`text/event-stream`) from `AdeckDaemon` over loopback TCP
/// or UDS fallback, invoking `event_cb` for every event until EOF or cancel.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn adeck_desk_daemon_client_stream_sse(
    client: *const AdeckDeskDaemonClient,
    method: *const c_char,
    path: *const c_char,
    body_ptr_or_null: *const u8,
    body_len: usize,
    initial_seq: i64,
    connect_timeout_ms: u64,
    cancel_token_or_null: *const AdeckDeskCancelToken,
    endpoint_override_json_or_null: *const c_char,
    event_cb: SseEventCbFn,
    event_ctx: *mut c_void,
    out_http_status: *mut i32,
    out_error: *mut *mut c_char,
) -> i32 {
    let (Some(client), Some(method_str), Some(path_str)) = (
        unsafe { client.as_ref() },
        cstr_to_str(method),
        cstr_to_str(path),
    ) else {
        unsafe { write_out_error(out_error, "invalid arguments") };
        return STATUS_OTHER;
    };

    let body: Option<&[u8]> = if !body_ptr_or_null.is_null() {
        Some(unsafe { std::slice::from_raw_parts(body_ptr_or_null, body_len) })
    } else {
        None
    };

    let endpoint_override: Option<AdeckDaemonEndpoint> =
        cstr_to_str(endpoint_override_json_or_null).and_then(|s| serde_json::from_str(s).ok());
    let cancel_flag = unsafe { cancel_token_or_null.as_ref() }.map(|t| &t.flag);
    let connect_timeout = Duration::from_millis(connect_timeout_ms.max(250));

    let res = client.inner.stream_sse(
        method_str,
        path_str,
        body,
        initial_seq,
        connect_timeout,
        cancel_flag,
        endpoint_override.as_ref(),
        |ev| {
            if let Some(cb) = event_cb {
                let ev_type = CString::new(ev.event_type.replace('\0', "")).ok();
                let raw_json = CString::new(ev.raw_json.replace('\0', "")).ok();
                if let (Some(et), Some(rj)) = (ev_type, raw_json) {
                    unsafe { cb(ev.seq, et.as_ptr(), rj.as_ptr(), event_ctx) };
                }
            }
        },
    );

    match res {
        Ok(()) => STATUS_OK,
        Err(err) => {
            if let DaemonClientError::Http {
                status_code,
                ref message,
                ..
            } = err
            {
                if !out_http_status.is_null() {
                    unsafe { *out_http_status = status_code as i32 };
                }
                unsafe { write_out_error(out_error, message.clone()) };
                return STATUS_HTTP_ERROR;
            }
            let code = status_for_daemon_error(&err);
            unsafe { write_out_error(out_error, err.to_string()) };
            code
        }
    }
}
