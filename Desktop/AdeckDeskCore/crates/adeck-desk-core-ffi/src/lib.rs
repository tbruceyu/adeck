#![allow(clippy::missing_safety_doc)]

mod daemon_ffi;
mod floating_bubble_ffi;
mod ssh_ffi;

use std::ffi::{CStr, CString, c_char, c_void};
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use adeck_desk_core::{
    CLIPBOARD_AUTO_COMPRESS_THRESHOLD_BYTES, ChannelError, MAX_BATCH_IMAGE_BYTES,
    MAX_SINGLE_IMAGE_BYTES, REMOTE_SSH_HELPER_PY, detect_image_extension,
    format_path_for_terminal_paste, is_ssh_client_executable, make_safe_remote_image_filename,
    parent_pid, shell_quote_posix,
};

#[cfg(unix)]
use adeck_desk_core::RemoteSshChannelBroker;

const STATUS_OK: i32 = 0;
const STATUS_CANCELLED: i32 = 1;
const STATUS_PAYLOAD_TOO_LARGE: i32 = 2;
const STATUS_INVALID_IMAGE: i32 = 3;
const STATUS_UNAVAILABLE: i32 = 4;
const STATUS_TIMEOUT: i32 = 5;
const STATUS_REMOTE: i32 = 6;
const STATUS_OTHER: i32 = -1;

pub type PeerResolverFn = Option<
    unsafe extern "C" fn(
        peer_pid: i32,
        exe_path: *const c_char,
        out_surface_id: *mut c_char,
        out_cap: usize,
        ctx: *mut c_void,
    ) -> bool,
>;

pub type StateCbFn =
    Option<unsafe extern "C" fn(surface_id: *const c_char, connected: bool, ctx: *mut c_void)>;

pub type ProgressCbFn = Option<unsafe extern "C" fn(progress: f64, ctx: *mut c_void)>;

#[cfg(unix)]
pub struct AdeckDeskBroker {
    inner: RemoteSshChannelBroker,
}

#[cfg(not(unix))]
pub struct AdeckDeskBroker;

pub struct AdeckDeskCancelToken {
    pub(crate) flag: AtomicBool,
}

pub(crate) fn cstr_to_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr).to_str().ok() }
}

pub(crate) fn into_c_string(s: impl Into<String>) -> *mut c_char {
    let raw = s.into().replace('\0', "");
    CString::new(raw)
        .map(CString::into_raw)
        .unwrap_or(std::ptr::null_mut())
}

pub(crate) unsafe fn write_out_error(out_error: *mut *mut c_char, msg: impl Into<String>) {
    if !out_error.is_null() {
        unsafe {
            *out_error = into_c_string(msg);
        }
    }
}

fn status_for_error(err: &ChannelError) -> i32 {
    match err {
        ChannelError::Cancelled => STATUS_CANCELLED,
        ChannelError::PayloadTooLarge { .. } | ChannelError::BatchTooLarge { .. } => {
            STATUS_PAYLOAD_TOO_LARGE
        }
        ChannelError::InvalidImageData => STATUS_INVALID_IMAGE,
        ChannelError::ChannelUnavailable(_) | ChannelError::Disconnected => STATUS_UNAVAILABLE,
        ChannelError::Timeout => STATUS_TIMEOUT,
        ChannelError::RemoteError(_) => STATUS_REMOTE,
        _ => STATUS_OTHER,
    }
}

// MARK: - Memory helpers

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_bytes_free(ptr: *mut u8, len: usize) {
    if !ptr.is_null() && len > 0 {
        unsafe {
            let slice = std::ptr::slice_from_raw_parts_mut(ptr, len);
            drop(Box::from_raw(slice));
        }
    }
}

// MARK: - Constants & Utilities

#[unsafe(no_mangle)]
pub extern "C" fn adeck_desk_max_single_image_bytes() -> usize {
    MAX_SINGLE_IMAGE_BYTES
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_desk_max_batch_image_bytes() -> usize {
    MAX_BATCH_IMAGE_BYTES
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_desk_clipboard_auto_compress_threshold_bytes() -> usize {
    CLIPBOARD_AUTO_COMPRESS_THRESHOLD_BYTES
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_detect_image_ext(
    data: *const u8,
    len: usize,
) -> *mut c_char {
    if data.is_null() || len == 0 {
        return std::ptr::null_mut();
    }
    let slice = unsafe { std::slice::from_raw_parts(data, len) };
    match detect_image_extension(slice) {
        Some(ext) => into_c_string(ext),
        None => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_make_safe_image_filename(
    preferred_ext: *const c_char,
    random_token_or_null: *const c_char,
) -> *mut c_char {
    let ext = cstr_to_str(preferred_ext).unwrap_or("png");
    let tok = cstr_to_str(random_token_or_null);
    into_c_string(make_safe_remote_image_filename(ext, tok))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_format_path_for_paste(path: *const c_char) -> *mut c_char {
    let p = cstr_to_str(path).unwrap_or("");
    into_c_string(format_path_for_terminal_paste(p))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_shell_quote_posix(value: *const c_char) -> *mut c_char {
    let v = cstr_to_str(value).unwrap_or("");
    into_c_string(shell_quote_posix(v))
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_desk_helper_script_py() -> *mut c_char {
    into_c_string(REMOTE_SSH_HELPER_PY)
}

// MARK: - Peer Inspection

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_peer_is_ssh_client(exe_path: *const c_char) -> bool {
    is_ssh_client_executable(cstr_to_str(exe_path))
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_desk_peer_has_ancestor(
    pid: i32,
    ancestor_pid: i32,
    max_depth: usize,
) -> bool {
    adeck_desk_core::has_ancestor(pid, ancestor_pid, max_depth)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_desk_peer_parent_pid(pid: i32) -> i32 {
    parent_pid(pid).unwrap_or(0)
}

#[unsafe(no_mangle)]
pub extern "C" fn adeck_desk_peer_executable_path(pid: i32) -> *mut c_char {
    match adeck_desk_core::executable_path(pid) {
        Some(p) => into_c_string(p),
        None => std::ptr::null_mut(),
    }
}

// MARK: - Cancel Token

#[unsafe(no_mangle)]
pub extern "C" fn adeck_desk_cancel_token_new() -> *mut AdeckDeskCancelToken {
    Box::into_raw(Box::new(AdeckDeskCancelToken {
        flag: AtomicBool::new(false),
    }))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_cancel_token_cancel(token: *const AdeckDeskCancelToken) {
    if let Some(tok) = unsafe { token.as_ref() } {
        tok.flag.store(true, Ordering::Release);
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_cancel_token_free(token: *mut AdeckDeskCancelToken) {
    if !token.is_null() {
        unsafe {
            drop(Box::from_raw(token));
        }
    }
}

// MARK: - Broker Lifecycle

#[unsafe(no_mangle)]
pub extern "C" fn adeck_desk_broker_new() -> *mut AdeckDeskBroker {
    #[cfg(unix)]
    {
        Box::into_raw(Box::new(AdeckDeskBroker {
            inner: RemoteSshChannelBroker::new(),
        }))
    }
    #[cfg(not(unix))]
    {
        Box::into_raw(Box::new(AdeckDeskBroker))
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_broker_free(broker: *mut AdeckDeskBroker) {
    if !broker.is_null() {
        unsafe {
            drop(Box::from_raw(broker));
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_broker_set_peer_resolver(
    broker: *mut AdeckDeskBroker,
    resolver: PeerResolverFn,
    ctx: *mut c_void,
) {
    #[cfg(unix)]
    {
        let Some(broker) = (unsafe { broker.as_ref() }) else {
            return;
        };
        let Some(cb) = resolver else {
            return;
        };
        let ctx_addr = ctx as usize;
        broker
            .inner
            .set_peer_surface_resolver(Arc::new(move |pid, exe_path| {
                let exe_c = exe_path.and_then(|s| CString::new(s).ok());
                let exe_ptr = exe_c
                    .as_ref()
                    .map(|c| c.as_ptr())
                    .unwrap_or(std::ptr::null());
                let mut out_buf = [0u8; 256];
                let ok = unsafe {
                    cb(
                        pid,
                        exe_ptr,
                        out_buf.as_mut_ptr().cast::<c_char>(),
                        out_buf.len(),
                        ctx_addr as *mut c_void,
                    )
                };
                if !ok {
                    return None;
                }
                let nul_pos = out_buf.iter().position(|&b| b == 0).unwrap_or(out_buf.len());
                let s = std::str::from_utf8(&out_buf[..nul_pos]).ok()?;
                if s.is_empty() {
                    None
                } else {
                    Some(s.to_string())
                }
            }));
    }
    #[cfg(not(unix))]
    let _ = (broker, resolver, ctx);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_broker_set_state_callback(
    broker: *mut AdeckDeskBroker,
    cb: StateCbFn,
    ctx: *mut c_void,
) {
    #[cfg(unix)]
    {
        let Some(broker) = (unsafe { broker.as_ref() }) else {
            return;
        };
        let Some(func) = cb else {
            return;
        };
        let ctx_addr = ctx as usize;
        broker.inner.set_state_callback(Arc::new(move |sid, connected| {
            if let Ok(c_sid) = CString::new(sid) {
                unsafe {
                    func(c_sid.as_ptr(), connected, ctx_addr as *mut c_void);
                }
            }
        }));
    }
    #[cfg(not(unix))]
    let _ = (broker, cb, ctx);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_broker_start(
    broker: *mut AdeckDeskBroker,
    custom_dir_or_null: *const c_char,
    out_error: *mut *mut c_char,
) -> *mut c_char {
    #[cfg(unix)]
    {
        let Some(broker) = (unsafe { broker.as_ref() }) else {
            unsafe { write_out_error(out_error, "null broker") };
            return std::ptr::null_mut();
        };
        let custom_dir = cstr_to_str(custom_dir_or_null).map(Path::new);
        match broker.inner.start(custom_dir) {
            Ok(path) => into_c_string(path.to_string_lossy().into_owned()),
            Err(err) => {
                unsafe { write_out_error(out_error, err.to_string()) };
                std::ptr::null_mut()
            }
        }
    }
    #[cfg(not(unix))]
    {
        let _ = (broker, custom_dir_or_null);
        unsafe { write_out_error(out_error, "Unix domain socket broker unsupported on this OS") };
        std::ptr::null_mut()
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_broker_stop(broker: *mut AdeckDeskBroker) {
    #[cfg(unix)]
    if let Some(broker) = unsafe { broker.as_ref() } {
        broker.inner.stop();
    }
    #[cfg(not(unix))]
    let _ = broker;
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_broker_socket_path(
    broker: *const AdeckDeskBroker,
) -> *mut c_char {
    #[cfg(unix)]
    {
        let Some(broker) = (unsafe { broker.as_ref() }) else {
            return std::ptr::null_mut();
        };
        match broker.inner.socket_path() {
            Some(p) => into_c_string(p.to_string_lossy().into_owned()),
            None => std::ptr::null_mut(),
        }
    }
    #[cfg(not(unix))]
    {
        let _ = broker;
        std::ptr::null_mut()
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_broker_register_surface(
    broker: *mut AdeckDeskBroker,
    surface_id: *const c_char,
) {
    #[cfg(unix)]
    if let (Some(broker), Some(sid)) = (unsafe { broker.as_ref() }, cstr_to_str(surface_id)) {
        broker.inner.register_live_surface(sid);
    }
    #[cfg(not(unix))]
    let _ = (broker, surface_id);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_broker_unregister_surface(
    broker: *mut AdeckDeskBroker,
    surface_id: *const c_char,
) {
    #[cfg(unix)]
    if let (Some(broker), Some(sid)) = (unsafe { broker.as_ref() }, cstr_to_str(surface_id)) {
        broker.inner.unregister_live_surface(sid);
    }
    #[cfg(not(unix))]
    let _ = (broker, surface_id);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_broker_snapshot_surfaces_json(
    broker: *const AdeckDeskBroker,
) -> *mut c_char {
    #[cfg(unix)]
    {
        let Some(broker) = (unsafe { broker.as_ref() }) else {
            return into_c_string("[]");
        };
        let list = broker.inner.snapshot_live_surfaces();
        let json = serde_json::to_string(&list).unwrap_or_else(|_| "[]".to_string());
        into_c_string(json)
    }
    #[cfg(not(unix))]
    {
        let _ = broker;
        into_c_string("[]")
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_broker_has_live_channel(
    broker: *const AdeckDeskBroker,
    surface_id: *const c_char,
) -> bool {
    #[cfg(unix)]
    {
        let (Some(broker), Some(sid)) = (unsafe { broker.as_ref() }, cstr_to_str(surface_id))
        else {
            return false;
        };
        broker.inner.has_live_channel(sid)
    }
    #[cfg(not(unix))]
    {
        let _ = (broker, surface_id);
        false
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_broker_disconnect_surface(
    broker: *mut AdeckDeskBroker,
    surface_id: *const c_char,
) {
    #[cfg(unix)]
    if let (Some(broker), Some(sid)) = (unsafe { broker.as_ref() }, cstr_to_str(surface_id)) {
        broker.inner.disconnect_surface(sid);
    }
    #[cfg(not(unix))]
    let _ = (broker, surface_id);
}

// MARK: - Chunked Upload & Generic RPC

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_broker_upload_image(
    broker: *const AdeckDeskBroker,
    surface_id: *const c_char,
    data_ptr: *const u8,
    data_len: usize,
    preferred_ext: *const c_char,
    timeout_per_chunk_ms: u64,
    cancel_token_or_null: *const AdeckDeskCancelToken,
    progress_cb_or_null: ProgressCbFn,
    progress_ctx: *mut c_void,
    out_remote_path: *mut *mut c_char,
    out_byte_count: *mut usize,
    out_error: *mut *mut c_char,
) -> i32 {
    #[cfg(unix)]
    {
        let (Some(broker), Some(sid)) = (unsafe { broker.as_ref() }, cstr_to_str(surface_id))
        else {
            unsafe { write_out_error(out_error, "invalid broker or surface_id") };
            return STATUS_UNAVAILABLE;
        };
        let Some(ch) = broker.inner.channel(sid) else {
            unsafe { write_out_error(out_error, "Remote SSH channel unavailable") };
            return STATUS_UNAVAILABLE;
        };
        if data_ptr.is_null() || data_len == 0 {
            unsafe { write_out_error(out_error, "Unsupported or corrupted image data") };
            return STATUS_INVALID_IMAGE;
        }
        let data = unsafe { std::slice::from_raw_parts(data_ptr, data_len) };
        let ext = cstr_to_str(preferred_ext).unwrap_or("png");
        let timeout = Duration::from_millis(timeout_per_chunk_ms.max(1000));
        let cancel_ref = unsafe { cancel_token_or_null.as_ref() }.map(|t| &t.flag);

        let res = ch.upload_image(data, ext, timeout, cancel_ref, |p| {
            if let Some(cb) = progress_cb_or_null {
                unsafe {
                    cb(p, progress_ctx);
                }
            }
        });
        match res {
            Ok(uploaded) => {
                if !out_remote_path.is_null() {
                    unsafe {
                        *out_remote_path = into_c_string(uploaded.remote_path);
                    }
                }
                if !out_byte_count.is_null() {
                    unsafe {
                        *out_byte_count = uploaded.byte_count;
                    }
                }
                STATUS_OK
            }
            Err(err) => {
                let code = status_for_error(&err);
                unsafe { write_out_error(out_error, err.to_string()) };
                code
            }
        }
    }
    #[cfg(not(unix))]
    {
        let _ = (
            broker,
            surface_id,
            data_ptr,
            data_len,
            preferred_ext,
            timeout_per_chunk_ms,
            cancel_token_or_null,
            progress_cb_or_null,
            progress_ctx,
            out_remote_path,
            out_byte_count,
        );
        unsafe { write_out_error(out_error, "Unsupported OS") };
        STATUS_UNAVAILABLE
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_broker_request_json(
    broker: *const AdeckDeskBroker,
    surface_id: *const c_char,
    op: *const c_char,
    fields_json: *const c_char,
    payload_ptr: *const u8,
    payload_len: usize,
    timeout_ms: u64,
    out_header_json: *mut *mut c_char,
    out_payload_ptr: *mut *mut u8,
    out_payload_len: *mut usize,
    out_error: *mut *mut c_char,
) -> i32 {
    #[cfg(unix)]
    {
        let (Some(broker), Some(sid), Some(op_str)) = (
            unsafe { broker.as_ref() },
            cstr_to_str(surface_id),
            cstr_to_str(op),
        ) else {
            unsafe { write_out_error(out_error, "invalid arguments") };
            return STATUS_OTHER;
        };
        let Some(ch) = broker.inner.channel(sid) else {
            unsafe { write_out_error(out_error, "Remote SSH channel unavailable") };
            return STATUS_UNAVAILABLE;
        };
        let fields_map: serde_json::Map<String, serde_json::Value> =
            match cstr_to_str(fields_json) {
                Some(raw) if !raw.trim().is_empty() => match serde_json::from_str(raw) {
                    Ok(serde_json::Value::Object(m)) => m,
                    _ => {
                        unsafe { write_out_error(out_error, "fields_json must be a JSON object") };
                        return STATUS_OTHER;
                    }
                },
                _ => serde_json::Map::new(),
            };
        let payload = if payload_ptr.is_null() || payload_len == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(payload_ptr, payload_len) }
        };
        let timeout = Duration::from_millis(timeout_ms.max(1000));
        match ch.request(op_str, fields_map, payload, timeout) {
            Ok((hdr, resp_payload)) => {
                if !out_header_json.is_null() {
                    let s = serde_json::to_string(&serde_json::Value::Object(hdr))
                        .unwrap_or_else(|_| "{}".to_string());
                    unsafe {
                        *out_header_json = into_c_string(s);
                    }
                }
                if !out_payload_ptr.is_null() && !out_payload_len.is_null() {
                    if resp_payload.is_empty() {
                        unsafe {
                            *out_payload_ptr = std::ptr::null_mut();
                            *out_payload_len = 0;
                        }
                    } else {
                        let boxed = resp_payload.into_boxed_slice();
                        let len = boxed.len();
                        let raw = Box::into_raw(boxed) as *mut u8;
                        unsafe {
                            *out_payload_ptr = raw;
                            *out_payload_len = len;
                        }
                    }
                }
                STATUS_OK
            }
            Err(err) => {
                let code = status_for_error(&err);
                unsafe { write_out_error(out_error, err.to_string()) };
                code
            }
        }
    }
    #[cfg(not(unix))]
    {
        let _ = (
            broker,
            surface_id,
            op,
            fields_json,
            payload_ptr,
            payload_len,
            timeout_ms,
            out_header_json,
            out_payload_ptr,
            out_payload_len,
        );
        unsafe { write_out_error(out_error, "Unsupported OS") };
        STATUS_UNAVAILABLE
    }
}

/// Resolves a clean, disambiguated remote terminal title via the canonical
/// `adeck-protocol::remote_title` implementation shared across macOS, daemon, and iOS.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_remote_resolve_terminal_title(
    title_override_or_null: *const std::ffi::c_char,
    agent_title_or_null: *const std::ffi::c_char,
    surface_title: *const std::ffi::c_char,
    working_directory_or_null: *const std::ffi::c_char,
    remote_host_or_null: *const std::ffi::c_char,
    fallback_title: *const std::ffi::c_char,
) -> *mut std::ffi::c_char {
    let opt_str = |ptr: *const std::ffi::c_char| -> Option<&str> {
        if ptr.is_null() {
            return None;
        }
        unsafe { std::ffi::CStr::from_ptr(ptr) }.to_str().ok()
    };
    let resolved = adeck_protocol::remote_title::resolve_terminal_title(
        opt_str(title_override_or_null),
        opt_str(agent_title_or_null),
        opt_str(surface_title).unwrap_or(""),
        opt_str(working_directory_or_null),
        opt_str(remote_host_or_null),
        opt_str(fallback_title).unwrap_or("Terminal"),
    );
    into_c_string(resolved)
}
