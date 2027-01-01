use std::collections::{HashMap, HashSet};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{Map, Value, json};

use crate::peer_verify;
use crate::protocol::{
    self, ChannelError, HelloInfo, ListDirResult, MAX_HEADER_BYTES, MAX_PAYLOAD_BYTES,
    MAX_SINGLE_IMAGE_BYTES, PROTOCOL_VERSION, RemoteDirEntry, RemoteFileStat, RemoteGitOperation,
    RemoteGitResult, UPLOAD_CHUNK_BYTES, UploadImageResult, WriteFileResult,
};

#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
#[cfg(unix)]
use std::os::unix::io::AsRawFd;
#[cfg(unix)]
use std::os::unix::net::{UnixListener, UnixStream};

/// Callback resolving a kernel-verified connecting peer PID + executable path
/// to an owning terminal `surface_id`, or `None` to reject immediately.
pub type PeerSurfaceResolver = Arc<dyn Fn(i32, Option<&str>) -> Option<String> + Send + Sync>;

/// Optional callback invoked when a surface channel connects or disconnects.
pub type ChannelStateCallback = Arc<dyn Fn(&str, bool) + Send + Sync>;

#[cfg(unix)]
struct StreamState {
    stream: Option<UnixStream>,
    next_request_id: u64,
}

#[cfg(unix)]
type DisconnectCallback = Arc<dyn Fn(&str) + Send + Sync>;

/// Authenticated reverse-SSH Unix socket channel bound to one terminal surface.
///
/// Holds a 256-bit random session token strictly in process memory and serves
/// framed RPC requests without spawning child processes or exposing ControlMaster.
#[cfg(unix)]
pub struct RemoteSshChannel {
    surface_id: String,
    peer_pid: i32,
    hello_info: HelloInfo,
    session_token: String,
    state: Mutex<StreamState>,
    closed: AtomicBool,
    on_disconnect: Option<DisconnectCallback>,
}

#[cfg(unix)]
impl RemoteSshChannel {
    pub fn surface_id(&self) -> &str {
        &self.surface_id
    }

    pub fn peer_pid(&self) -> i32 {
        self.peer_pid
    }

    pub fn hello_info(&self) -> &HelloInfo {
        &self.hello_info
    }

    pub fn is_alive(&self) -> bool {
        !self.closed.load(Ordering::Acquire)
    }

    pub fn close(&self) {
        if self.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        if let Ok(mut guard) = self.state.lock()
            && let Some(stream) = guard.stream.take()
        {
            let _ = stream.shutdown(std::net::Shutdown::Both);
        }
        if let Some(ref cb) = self.on_disconnect {
            cb(&self.surface_id);
        }
    }

    /// Executes one authenticated framed RPC request and returns `(header_json, payload_bytes)`.
    pub fn request(
        &self,
        op: &str,
        mut fields: Map<String, Value>,
        payload: &[u8],
        timeout: Duration,
    ) -> Result<(Map<String, Value>, Vec<u8>), ChannelError> {
        if self.closed.load(Ordering::Acquire) {
            return Err(ChannelError::Disconnected);
        }

        let mut guard = self.state.lock().map_err(|_| ChannelError::Disconnected)?;
        if guard.stream.is_none() {
            return Err(ChannelError::Disconnected);
        }

        let req_id = guard.next_request_id;
        guard.next_request_id = guard.next_request_id.wrapping_add(1);

        fields.insert("id".to_string(), Value::from(req_id));
        fields.insert("op".to_string(), Value::from(op));
        fields.insert("token".to_string(), Value::from(self.session_token.as_str()));

        let frame = protocol::encode_frame(fields, payload)?;
        let Some(ref mut stream) = guard.stream else {
            return Err(ChannelError::Disconnected);
        };
        let clamped_timeout = timeout.max(Duration::from_secs(1));
        let _ = stream.set_read_timeout(Some(clamped_timeout));
        let _ = stream.set_write_timeout(Some(clamped_timeout));

        if stream.write_all(&frame).is_err() {
            drop(guard);
            self.close();
            return Err(ChannelError::Disconnected);
        }

        let resp = read_frame(stream);
        drop(guard);

        match resp {
            Ok((hdr, resp_payload)) => {
                let ok = hdr.get("ok").and_then(Value::as_bool).unwrap_or(false);
                if !ok {
                    let msg = hdr
                        .get("error")
                        .and_then(Value::as_str)
                        .unwrap_or("remote RPC error")
                        .to_string();
                    return Err(ChannelError::RemoteError(msg));
                }
                Ok((hdr, resp_payload))
            }
            Err(err) => {
                if matches!(err, ChannelError::Disconnected | ChannelError::Timeout) {
                    self.close();
                }
                Err(err)
            }
        }
    }

    /// Streams an image to the remote host's private cache directory in 256 KiB
    /// chunks with progress updates and instant `.part` cleanup on cancellation.
    pub fn upload_image<F>(
        &self,
        data: &[u8],
        preferred_extension: &str,
        timeout_per_chunk: Duration,
        cancel_flag: Option<&AtomicBool>,
        mut on_progress: F,
    ) -> Result<UploadImageResult, ChannelError>
    where
        F: FnMut(f64),
    {
        if data.is_empty() {
            return Err(ChannelError::InvalidImageData);
        }
        if data.len() > MAX_SINGLE_IMAGE_BYTES {
            return Err(ChannelError::PayloadTooLarge {
                bytes: data.len(),
                limit: MAX_SINGLE_IMAGE_BYTES,
            });
        }
        let detected_ext =
            protocol::detect_image_extension(data).ok_or(ChannelError::InvalidImageData)?;
        let effective_ext = if protocol::is_supported_image_extension(preferred_extension) {
            preferred_extension
        } else {
            detected_ext
        };
        let filename = protocol::make_safe_remote_image_filename(effective_ext, None);
        let upload_id = protocol::random_hex(16);

        let mut start_fields = Map::new();
        start_fields.insert("upload_id".to_string(), json!(upload_id));
        start_fields.insert("filename".to_string(), json!(filename));
        start_fields.insert("total_bytes".to_string(), json!(data.len() as u64));
        self.request("upload_image_start", start_fields, &[], timeout_per_chunk)?;

        let total = data.len();
        let mut offset = 0usize;

        while offset < total {
            if cancel_flag.is_some_and(|c| c.load(Ordering::Acquire)) {
                self.abort_upload(&upload_id);
                return Err(ChannelError::Cancelled);
            }
            let end = (offset + UPLOAD_CHUNK_BYTES).min(total);
            let mut chunk_fields = Map::new();
            chunk_fields.insert("upload_id".to_string(), json!(upload_id));
            if let Err(err) = self.request(
                "upload_image_chunk",
                chunk_fields,
                &data[offset..end],
                timeout_per_chunk,
            ) {
                self.abort_upload(&upload_id);
                return Err(err);
            }
            offset = end;
            on_progress(offset as f64 / total as f64);
        }

        if cancel_flag.is_some_and(|c| c.load(Ordering::Acquire)) {
            self.abort_upload(&upload_id);
            return Err(ChannelError::Cancelled);
        }

        let mut commit_fields = Map::new();
        commit_fields.insert("upload_id".to_string(), json!(upload_id));
        let (hdr, _) = self.request("upload_image_commit", commit_fields, &[], timeout_per_chunk)?;
        let remote_path = hdr
            .get("path")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| {
                ChannelError::ProtocolViolation("Missing remote path in commit response".into())
            })?
            .to_string();
        let byte_count = hdr
            .get("bytes")
            .and_then(Value::as_u64)
            .map(|n| n as usize)
            .unwrap_or(total);
        Ok(UploadImageResult {
            remote_path,
            byte_count,
        })
    }

    fn abort_upload(&self, upload_id: &str) {
        let mut fields = Map::new();
        fields.insert("upload_id".to_string(), json!(upload_id));
        let _ = self.request("upload_image_abort", fields, &[], Duration::from_secs(5));
    }

    pub fn resolve_path(&self, path: &str, timeout: Duration) -> Result<String, ChannelError> {
        let mut fields = Map::new();
        fields.insert("path".to_string(), json!(path));
        let (hdr, _) = self.request("resolve_path", fields, &[], timeout)?;
        hdr.get("path")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .ok_or_else(|| ChannelError::ProtocolViolation("Missing path".into()))
    }

    pub fn stat_file(&self, path: &str, timeout: Duration) -> Result<RemoteFileStat, ChannelError> {
        let mut fields = Map::new();
        fields.insert("path".to_string(), json!(path));
        let (hdr, _) = self.request("stat_file", fields, &[], timeout)?;
        Ok(RemoteFileStat {
            exists: hdr.get("exists").and_then(Value::as_bool).unwrap_or(false),
            is_dir: hdr.get("is_dir").and_then(Value::as_bool).unwrap_or(false),
            size: hdr.get("size").and_then(Value::as_i64).unwrap_or(0),
            mtime: hdr.get("mtime").and_then(Value::as_f64).unwrap_or(0.0),
        })
    }

    pub fn read_file(
        &self,
        path: &str,
        max_bytes: usize,
        timeout: Duration,
    ) -> Result<Vec<u8>, ChannelError> {
        let mut fields = Map::new();
        fields.insert("path".to_string(), json!(path));
        fields.insert("max_bytes".to_string(), json!(max_bytes as u64));
        let (_, payload) = self.request("read_file", fields, &[], timeout)?;
        Ok(payload)
    }

    pub fn list_dir(
        &self,
        path: &str,
        limit: usize,
        show_hidden: bool,
        timeout: Duration,
    ) -> Result<ListDirResult, ChannelError> {
        let mut fields = Map::new();
        fields.insert("path".to_string(), json!(path));
        fields.insert("limit".to_string(), json!(limit as u64));
        fields.insert("show_hidden".to_string(), json!(show_hidden));
        let (hdr, _) = self.request("list_dir", fields, &[], timeout)?;
        let truncated = hdr.get("truncated").and_then(Value::as_bool).unwrap_or(false);
        let entries = hdr
            .get("entries")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(|item| {
                        let name = item.get("name")?.as_str()?.to_string();
                        let full_path = item.get("full_path")?.as_str()?.to_string();
                        Some(RemoteDirEntry {
                            name,
                            full_path,
                            is_dir: item.get("is_dir").and_then(Value::as_bool).unwrap_or(false),
                            is_symlink: item
                                .get("is_symlink")
                                .and_then(Value::as_bool)
                                .unwrap_or(false),
                            size: item.get("size").and_then(Value::as_i64).unwrap_or(0),
                            mtime: item.get("mtime").and_then(Value::as_f64).unwrap_or(0.0),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();
        Ok(ListDirResult { entries, truncated })
    }

    pub fn search_files(
        &self,
        root: &str,
        query: &str,
        limit: usize,
        timeout: Duration,
    ) -> Result<Vec<String>, ChannelError> {
        let mut fields = Map::new();
        fields.insert("root".to_string(), json!(root));
        fields.insert("query".to_string(), json!(query));
        fields.insert("limit".to_string(), json!(limit as u64));
        let (hdr, _) = self.request("search_files", fields, &[], timeout)?;
        Ok(hdr
            .get("paths")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(ToOwned::to_owned))
                    .collect()
            })
            .unwrap_or_default())
    }

    pub fn write_file_atomic(
        &self,
        path: &str,
        data: &[u8],
        expected_mtime: Option<f64>,
        timeout: Duration,
    ) -> WriteFileResult {
        let mut fields = Map::new();
        fields.insert("path".to_string(), json!(path));
        if let Some(mt) = expected_mtime {
            fields.insert("expected_mtime".to_string(), json!(mt));
        }
        match self.request("write_file_atomic", fields, data, timeout) {
            Ok((hdr, _)) => {
                if hdr.get("conflict").and_then(Value::as_bool) == Some(true) {
                    let remote_mtime = hdr
                        .get("remote_mtime")
                        .and_then(Value::as_f64)
                        .unwrap_or(0.0);
                    WriteFileResult::Conflict { remote_mtime }
                } else {
                    let new_mtime = hdr.get("new_mtime").and_then(Value::as_f64).unwrap_or(0.0);
                    WriteFileResult::Saved { new_mtime }
                }
            }
            Err(err) => WriteFileResult::Failed(err.to_string()),
        }
    }

    pub fn mutate_fs(
        &self,
        action: &str,
        path: &str,
        dest: Option<&str>,
        timeout: Duration,
    ) -> Result<(), ChannelError> {
        let mut fields = Map::new();
        fields.insert("action".to_string(), json!(action));
        fields.insert("path".to_string(), json!(path));
        if let Some(d) = dest {
            fields.insert("dest".to_string(), json!(d));
        }
        self.request("fs_mutate", fields, &[], timeout)?;
        Ok(())
    }

    pub fn detect_agent_clis(
        &self,
        candidates: &[&str],
        timeout: Duration,
    ) -> Result<Vec<String>, ChannelError> {
        let mut fields = Map::new();
        fields.insert("clis".to_string(), json!(candidates));
        let (hdr, _) = self.request("detect_agent_clis", fields, &[], timeout)?;
        Ok(hdr
            .get("clis")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(ToOwned::to_owned))
                    .collect()
            })
            .unwrap_or_default())
    }

    pub fn run_git(
        &self,
        cwd: &str,
        args: &[&str],
        stdin_data: &[u8],
        timeout: Duration,
    ) -> Result<RemoteGitResult, ChannelError> {
        let mut fields = Map::new();
        fields.insert("cwd".to_string(), json!(cwd));
        fields.insert("args".to_string(), json!(args));
        fields.insert("timeout".to_string(), json!(timeout.as_secs_f64()));
        let (hdr, stdout) = self.request(
            "git",
            fields,
            stdin_data,
            timeout + Duration::from_secs(3),
        )?;
        let status = hdr.get("exit_code").and_then(Value::as_i64).unwrap_or(-1) as i32;
        let stderr = hdr
            .get("stderr")
            .and_then(Value::as_str)
            .unwrap_or("")
            .as_bytes()
            .to_vec();
        Ok(RemoteGitResult {
            status,
            stdout,
            stderr,
        })
    }

    pub fn detect_git_operation(
        &self,
        git_dir: &str,
        timeout: Duration,
    ) -> Result<Option<RemoteGitOperation>, ChannelError> {
        let mut fields = Map::new();
        fields.insert("git_dir".to_string(), json!(git_dir));
        let (hdr, _) = self.request("detect_git_op", fields, &[], timeout)?;
        let Some(kind) = hdr
            .get("kind")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        else {
            return Ok(None);
        };
        Ok(Some(RemoteGitOperation {
            kind: kind.to_string(),
            current: hdr.get("current").and_then(Value::as_i64),
            total: hdr.get("total").and_then(Value::as_i64),
        }))
    }
}

#[cfg(unix)]
impl Drop for RemoteSshChannel {
    fn drop(&mut self) {
        self.close();
    }
}

#[cfg(unix)]
struct BrokerInner {
    socket_path: Option<PathBuf>,
    running: bool,
    peer_resolver: Option<PeerSurfaceResolver>,
    state_callback: Option<ChannelStateCallback>,
    live_surfaces: HashSet<String>,
    channels: HashMap<String, Arc<RemoteSshChannel>>,
}

/// App-wide broker managing one private Unix Domain Socket listener that accepts
/// reverse-SSH (`-R`) connections, verifies peer identity at the OS kernel level
/// (`LOCAL_PEERPID` on macOS / `SO_PEERCRED` on Linux), and conducts a 256-bit
/// in-memory token handshake.
#[cfg(unix)]
pub struct RemoteSshChannelBroker {
    inner: Arc<Mutex<BrokerInner>>,
}

#[cfg(unix)]
impl Default for RemoteSshChannelBroker {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(unix)]
impl RemoteSshChannelBroker {
    pub fn new() -> Self {
        Self {
            inner: Arc::new(Mutex::new(BrokerInner {
                socket_path: None,
                running: false,
                peer_resolver: None,
                state_callback: None,
                live_surfaces: HashSet::new(),
                channels: HashMap::new(),
            })),
        }
    }

    pub fn socket_path(&self) -> Option<PathBuf> {
        self.inner.lock().ok()?.socket_path.clone()
    }

    pub fn set_peer_surface_resolver(&self, resolver: PeerSurfaceResolver) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.peer_resolver = Some(resolver);
        }
    }

    pub fn set_state_callback(&self, cb: ChannelStateCallback) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.state_callback = Some(cb);
        }
    }

    pub fn register_live_surface(&self, surface_id: &str) {
        if surface_id.is_empty() {
            return;
        }
        if let Ok(mut guard) = self.inner.lock() {
            guard.live_surfaces.insert(surface_id.to_string());
        }
    }

    pub fn unregister_live_surface(&self, surface_id: &str) {
        if surface_id.is_empty() {
            return;
        }
        let removed = if let Ok(mut guard) = self.inner.lock() {
            guard.live_surfaces.remove(surface_id);
            guard.channels.remove(surface_id)
        } else {
            None
        };
        if let Some(ch) = removed {
            ch.close();
        }
    }

    pub fn snapshot_live_surfaces(&self) -> Vec<String> {
        self.inner
            .lock()
            .map(|g| g.live_surfaces.iter().cloned().collect())
            .unwrap_or_default()
    }

    pub fn channel(&self, surface_id: &str) -> Option<Arc<RemoteSshChannel>> {
        if surface_id.is_empty() {
            return None;
        }
        let guard = self.inner.lock().ok()?;
        let ch = guard.channels.get(surface_id)?;
        if ch.is_alive() {
            Some(Arc::clone(ch))
        } else {
            None
        }
    }

    pub fn has_live_channel(&self, surface_id: &str) -> bool {
        self.channel(surface_id).is_some()
    }

    pub fn disconnect_surface(&self, surface_id: &str) {
        let removed = self
            .inner
            .lock()
            .ok()
            .and_then(|mut g| g.channels.remove(surface_id));
        if let Some(ch) = removed {
            ch.close();
        }
    }

    /// Starts the local `0700`/`0600` Unix Domain Socket listener. Idempotent when already running.
    pub fn start(&self, custom_dir: Option<&Path>) -> Result<PathBuf, ChannelError> {
        {
            let guard = self.inner.lock().map_err(|_| ChannelError::Disconnected)?;
            if guard.running
                && let Some(ref existing) = guard.socket_path
            {
                return Ok(existing.clone());
            }
        }

        let dir = match custom_dir {
            Some(p) => p.to_path_buf(),
            None => PathBuf::from(format!("/tmp/adeck-rc-{}", peer_verify::current_uid())),
        };
        std::fs::create_dir_all(&dir).map_err(|e| ChannelError::Io(e.to_string()))?;
        let _ = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));

        // Refuse symlink or foreign-owned directory before binding.
        let meta = std::fs::symlink_metadata(&dir).map_err(|e| ChannelError::Io(e.to_string()))?;
        if !meta.file_type().is_dir() {
            return Err(ChannelError::Io("Refusing to bind in non-directory".into()));
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if meta.uid() != peer_verify::current_uid() {
                return Err(ChannelError::Io("Untrusted socket directory owner".into()));
            }
        }

        let sock_path = dir.join(format!("s-{}.sock", protocol::random_hex(4)));
        let _ = std::fs::remove_file(&sock_path);

        let listener =
            UnixListener::bind(&sock_path).map_err(|e| ChannelError::Io(e.to_string()))?;
        let _ = std::fs::set_permissions(&sock_path, std::fs::Permissions::from_mode(0o600));
        // Non-blocking poll loop lets `stop()` terminate cleanly without hanging accept().
        listener
            .set_nonblocking(true)
            .map_err(|e| ChannelError::Io(e.to_string()))?;

        {
            let mut guard = self.inner.lock().map_err(|_| ChannelError::Disconnected)?;
            guard.socket_path = Some(sock_path.clone());
            guard.running = true;
        }

        let inner_arc = Arc::clone(&self.inner);
        let thread_sock_path = sock_path.clone();
        std::thread::Builder::new()
            .name("adeck-desk-ssh-broker".to_string())
            .spawn(move || {
                run_accept_loop(listener, inner_arc, thread_sock_path);
            })
            .map_err(|e| ChannelError::Io(e.to_string()))?;

        Ok(sock_path)
    }

    pub fn stop(&self) {
        let (path, channels) = {
            let Ok(mut guard) = self.inner.lock() else {
                return;
            };
            guard.running = false;
            let path = guard.socket_path.take();
            let channels: Vec<Arc<RemoteSshChannel>> = guard.channels.drain().map(|(_, v)| v).collect();
            (path, channels)
        };
        if let Some(p) = path {
            let _ = std::fs::remove_file(p);
        }
        for ch in channels {
            ch.close();
        }
    }
}

#[cfg(unix)]
impl Drop for RemoteSshChannelBroker {
    fn drop(&mut self) {
        self.stop();
    }
}

#[cfg(unix)]
fn run_accept_loop(listener: UnixListener, inner: Arc<Mutex<BrokerInner>>, sock_path: PathBuf) {
    loop {
        let running = inner.lock().map(|g| g.running).unwrap_or(false);
        if !running {
            break;
        }
        match listener.accept() {
            Ok((stream, _)) => {
                let inner_clone = Arc::clone(&inner);
                let _ = std::thread::Builder::new()
                    .name("adeck-desk-ssh-handshake".to_string())
                    .spawn(move || authenticate_and_register(stream, inner_clone));
            }
            Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(25));
            }
            Err(_) => {
                std::thread::sleep(Duration::from_millis(50));
            }
        }
    }
    let _ = std::fs::remove_file(sock_path);
}

#[cfg(unix)]
fn authenticate_and_register(mut stream: UnixStream, inner: Arc<Mutex<BrokerInner>>) {
    let _ = stream.set_nonblocking(false);
    configure_no_sigpipe(&stream);

    // 1. Kernel peer UID + PID check.
    let Some(creds) = peer_verify::peer_credentials(stream.as_raw_fd()) else {
        let _ = stream.shutdown(std::net::Shutdown::Both);
        return;
    };
    if creds.uid != peer_verify::current_uid() {
        let _ = stream.shutdown(std::net::Shutdown::Both);
        return;
    }

    let exe = peer_verify::executable_path(creds.pid);
    let resolver = inner.lock().ok().and_then(|g| g.peer_resolver.clone());
    let Some(surface_id) = resolver.and_then(|r| r(creds.pid, exe.as_deref())) else {
        let _ = stream.shutdown(std::net::Shutdown::Both);
        return;
    };
    if surface_id.is_empty() {
        let _ = stream.shutdown(std::net::Shutdown::Both);
        return;
    }

    // 2. 256-bit in-memory session token handshake.
    let token = protocol::generate_session_token_hex();
    let hello_info = match perform_handshake(&mut stream, &token, Duration::from_secs(8)) {
        Ok(info) => info,
        Err(_) => {
            let _ = stream.shutdown(std::net::Shutdown::Both);
            return;
        }
    };

    let inner_disconnect = Arc::clone(&inner);
    let on_disconnect: Arc<dyn Fn(&str) + Send + Sync> = Arc::new(move |sid: &str| {
        let cb = {
            let Ok(mut guard) = inner_disconnect.lock() else {
                return;
            };
            if let Some(cur) = guard.channels.get(sid)
                && !cur.is_alive()
            {
                guard.channels.remove(sid);
            }
            guard.state_callback.clone()
        };
        if let Some(cb) = cb {
            cb(sid, false);
        }
    });

    let channel = Arc::new(RemoteSshChannel {
        surface_id: surface_id.clone(),
        peer_pid: creds.pid,
        hello_info,
        session_token: token,
        state: Mutex::new(StreamState {
            stream: Some(stream),
            next_request_id: 1,
        }),
        closed: AtomicBool::new(false),
        on_disconnect: Some(on_disconnect),
    });

    let (replaced, cb) = {
        let Ok(mut guard) = inner.lock() else {
            channel.close();
            return;
        };
        let replaced = guard.channels.insert(surface_id.clone(), channel);
        (replaced, guard.state_callback.clone())
    };
    if let Some(old) = replaced {
        old.close();
    }
    if let Some(cb) = cb {
        cb(&surface_id, true);
    }
}

#[cfg(unix)]
fn configure_no_sigpipe(stream: &UnixStream) {
    #[cfg(target_os = "macos")]
    unsafe {
        let val: libc::c_int = 1;
        libc::setsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_NOSIGPIPE,
            (&val as *const libc::c_int).cast::<libc::c_void>(),
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
    }
    #[cfg(not(target_os = "macos"))]
    let _ = stream;
}

#[cfg(unix)]
fn perform_handshake(
    stream: &mut UnixStream,
    token: &str,
    timeout: Duration,
) -> Result<HelloInfo, ChannelError> {
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));

    let mut hdr = Map::new();
    hdr.insert("id".to_string(), json!(0));
    hdr.insert("op".to_string(), json!("hello"));
    hdr.insert("v".to_string(), json!(PROTOCOL_VERSION));
    hdr.insert("token".to_string(), json!(token));

    let frame = protocol::encode_frame(hdr, &[])?;
    stream
        .write_all(&frame)
        .map_err(|e| ChannelError::HandshakeFailed(e.to_string()))?;

    let (resp, _) = read_frame(stream)?;
    if resp.get("ok").and_then(Value::as_bool) != Some(true) {
        let msg = resp
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("rejected")
            .to_string();
        return Err(ChannelError::HandshakeFailed(msg));
    }
    Ok(HelloInfo {
        uid: resp.get("uid").and_then(Value::as_i64).unwrap_or(0),
        home_dir: resp
            .get("home")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string(),
        image_cache_dir: resp
            .get("cache_dir")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string(),
    })
}

#[cfg(unix)]
fn read_exact_checked(stream: &mut UnixStream, len: usize) -> Result<Vec<u8>, ChannelError> {
    if len == 0 {
        return Ok(Vec::new());
    }
    let mut buf = vec![0u8; len];
    match stream.read_exact(&mut buf) {
        Ok(()) => Ok(buf),
        Err(err)
            if err.kind() == std::io::ErrorKind::WouldBlock
                || err.kind() == std::io::ErrorKind::TimedOut =>
        {
            Err(ChannelError::Timeout)
        }
        Err(_) => Err(ChannelError::Disconnected),
    }
}

#[cfg(unix)]
fn read_frame(stream: &mut UnixStream) -> Result<(Map<String, Value>, Vec<u8>), ChannelError> {
    let len_bytes = read_exact_checked(stream, 4)?;
    let header_len =
        u32::from_be_bytes([len_bytes[0], len_bytes[1], len_bytes[2], len_bytes[3]]) as usize;
    if header_len == 0 || header_len > MAX_HEADER_BYTES {
        return Err(ChannelError::ProtocolViolation(format!(
            "Invalid response header length: {header_len}"
        )));
    }
    let header_bytes = read_exact_checked(stream, header_len)?;
    let Value::Object(obj) = serde_json::from_slice::<Value>(&header_bytes)
        .map_err(|_| ChannelError::ProtocolViolation("Malformed response JSON header".into()))?
    else {
        return Err(ChannelError::ProtocolViolation(
            "Response header is not a JSON object".into(),
        ));
    };
    let payload_len = obj
        .get("payload_bytes")
        .and_then(Value::as_u64)
        .unwrap_or(0) as usize;
    if payload_len > MAX_PAYLOAD_BYTES {
        return Err(ChannelError::ProtocolViolation(format!(
            "Invalid response payload length: {payload_len}"
        )));
    }
    let payload = read_exact_checked(stream, payload_len)?;
    Ok((obj, payload))
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::helper_script::REMOTE_SSH_HELPER_PY;
    use std::process::{Child, Command, Stdio};
    use std::sync::atomic::AtomicI32;

    const MINIMAL_PNG: &[u8] = &[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44,
        0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F,
        0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00,
        0x01, 0x00, 0x00, 0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
        0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    ];

    fn make_temp_dir(prefix: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("{prefix}-{}", protocol::random_hex(4)));
        std::fs::create_dir_all(&p).unwrap();
        p
    }

    fn spawn_helper(sock_path: &Path, xdg_cache: Option<&Path>) -> Child {
        let mut cmd = Command::new("python3");
        cmd.arg("-c")
            .arg(REMOTE_SSH_HELPER_PY)
            .arg(sock_path)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        if let Some(cache) = xdg_cache {
            cmd.env("XDG_CACHE_HOME", cache);
        }
        cmd.spawn().expect("python3 must be available for tests")
    }

    fn wait_channel(broker: &RemoteSshChannelBroker, surface_id: &str) -> Arc<RemoteSshChannel> {
        for _ in 0..100 {
            if let Some(ch) = broker.channel(surface_id) {
                return ch;
            }
            std::thread::sleep(Duration::from_millis(30));
        }
        panic!("timed out waiting for channel {surface_id}");
    }

    #[test]
    fn rejects_unauthorized_peer_pid_at_kernel_boundary() {
        let tmp = make_temp_dir("adeck-desk-reject");
        let broker = RemoteSshChannelBroker::new();
        broker.set_peer_surface_resolver(Arc::new(|_, _| None));
        let sock = broker.start(Some(&tmp)).unwrap();

        let mut helper = spawn_helper(&sock, None);
        let mut exited = false;
        for _ in 0..80 {
            if helper.try_wait().unwrap().is_some() {
                exited = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        assert!(broker.channel("surf-1").is_none());
        assert!(exited, "unauthorized peer should see immediate EOF and exit");

        broker.stop();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn end_to_end_chunked_upload_cancel_read_write_and_git_allowlist() {
        let tmp = make_temp_dir("adeck-desk-e2e");
        let xdg_cache = tmp.join("xdg-cache");
        let workspace = tmp.join("workspace");
        std::fs::create_dir_all(&xdg_cache).unwrap();
        std::fs::create_dir_all(&workspace).unwrap();

        let broker = RemoteSshChannelBroker::new();
        let allowed_pid = Arc::new(AtomicI32::new(0));
        let allowed_pid_clone = Arc::clone(&allowed_pid);
        broker.set_peer_surface_resolver(Arc::new(move |pid, _| {
            let expected = allowed_pid_clone.load(Ordering::Acquire);
            if expected > 0 && pid == expected {
                Some("surf-rust-1".to_string())
            } else {
                None
            }
        }));
        let sock = broker.start(Some(&tmp)).unwrap();
        let mut helper = spawn_helper(&sock, Some(&xdg_cache));
        allowed_pid.store(helper.id() as i32, Ordering::Release);

        let ch = wait_channel(&broker, "surf-rust-1");

        // 1. Multi-chunk PNG upload + progress tracking + 0600 perms + read back.
        let mut big_png = MINIMAL_PNG.to_vec();
        big_png.extend(vec![0u8; 600_000]);
        let mut progress = Vec::new();
        let uploaded = ch
            .upload_image(&big_png, "png", Duration::from_secs(10), None, |p| {
                progress.push(p)
            })
            .unwrap();
        assert!(uploaded.remote_path.starts_with(xdg_cache.to_str().unwrap()));
        assert_eq!(uploaded.byte_count, big_png.len());
        assert!(progress.len() >= 3);
        assert!((*progress.last().unwrap() - 1.0).abs() < 0.001);

        let meta = std::fs::metadata(&uploaded.remote_path).unwrap();
        assert_eq!(meta.permissions().mode() & 0o777, 0o600);

        let read_back = ch
            .read_file(&uploaded.remote_path, 10 * 1024 * 1024, Duration::from_secs(10))
            .unwrap();
        assert_eq!(read_back, big_png);

        // 2. Instant cancel aborts chunked upload and removes `.part-*` file.
        let cancel = AtomicBool::new(false);
        let err = ch
            .upload_image(&big_png, "png", Duration::from_secs(10), Some(&cancel), |_| {
                cancel.store(true, Ordering::Release);
            })
            .unwrap_err();
        assert_eq!(err, ChannelError::Cancelled);
        let leftover_parts: Vec<_> = std::fs::read_dir(&ch.hello_info().image_cache_dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().starts_with(".part-"))
            .collect();
        assert!(leftover_parts.is_empty());

        // 3. Atomic write + conflict detection + stat + list_dir + search_files.
        let file_path = workspace.join("hello.txt");
        let file_str = file_path.to_str().unwrap();
        let mtime1 = match ch.write_file_atomic(file_str, b"v1", None, Duration::from_secs(10)) {
            WriteFileResult::Saved { new_mtime } => new_mtime,
            other => panic!("expected Saved, got {other:?}"),
        };
        let st = ch.stat_file(file_str, Duration::from_secs(5)).unwrap();
        assert!(st.exists && !st.is_dir && st.size == 2);

        match ch.write_file_atomic(file_str, b"v2", Some(mtime1 - 120.0), Duration::from_secs(5)) {
            WriteFileResult::Conflict { .. } => {}
            other => panic!("expected Conflict, got {other:?}"),
        }

        let listed = ch
            .list_dir(workspace.to_str().unwrap(), 100, true, Duration::from_secs(5))
            .unwrap();
        assert_eq!(listed.entries.len(), 1);
        assert_eq!(listed.entries[0].name, "hello.txt");

        let searched = ch
            .search_files(workspace.to_str().unwrap(), "hello", 50, Duration::from_secs(5))
            .unwrap();
        assert_eq!(searched, vec!["hello.txt"]);

        // 4. Reject non-image data and disallowed git subcommands.
        assert_eq!(
            ch.upload_image(b"#!/bin/sh\nrm -rf /", "png", Duration::from_secs(5), None, |_| {})
                .unwrap_err(),
            ChannelError::InvalidImageData
        );
        let disallowed = ch
            .run_git(
                workspace.to_str().unwrap(),
                &["daemon", "--version"],
                &[],
                Duration::from_secs(5),
            )
            .unwrap_err();
        assert!(disallowed.to_string().contains("git_subcommand_not_allowed"));

        // 5. Closing channel terminates helper cleanly on EOF.
        ch.close();
        for _ in 0..100 {
            if helper.try_wait().unwrap().is_some() {
                break;
            }
            std::thread::sleep(Duration::from_millis(30));
        }
        assert!(helper.try_wait().unwrap().is_some());

        broker.stop();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    fn encode_base64(input: &[u8]) -> String {
        const TABLE: &[u8; 64] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
        for chunk in input.chunks(3) {
            let b0 = chunk[0] as u32;
            let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
            let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
            let n = (b0 << 16) | (b1 << 8) | b2;
            out.push(TABLE[((n >> 18) & 0x3f) as usize] as char);
            out.push(TABLE[((n >> 12) & 0x3f) as usize] as char);
            out.push(if chunk.len() > 1 {
                TABLE[((n >> 6) & 0x3f) as usize] as char
            } else {
                '='
            });
            out.push(if chunk.len() > 2 {
                TABLE[(n & 0x3f) as usize] as char
            } else {
                '='
            });
        }
        out
    }

    #[test]
    fn bootstrap_shell_pipeline_launches_helper_and_uploads_image() {
        let tmp = make_temp_dir("adeck-desk-boot");
        let xdg_cache = tmp.join("xdg-cache");
        std::fs::create_dir_all(&xdg_cache).unwrap();

        let broker = RemoteSshChannelBroker::new();
        broker.set_peer_surface_resolver(Arc::new(|_pid, _exe| Some("surf-boot-1".to_string())));
        let sock = broker.start(Some(&tmp)).unwrap();

        // Exercise the exact POSIX `sh -c` launch snippet generated by `adeck +ssh`
        // (`Desktop/Vendor/ghostty/src/cli/ssh_marks.zig`) so stdin redirection bugs
        // (such as `python3 - ... </dev/null`) are caught immediately.
        let b64 = encode_base64(REMOTE_SSH_HELPER_PY.as_bytes());
        let shell_cmd = format!(
            "if command -v python3 >/dev/null 2>&1; then (printf %s {b64} </dev/null | python3 -c \"import base64,sys; exec(base64.b64decode(sys.stdin.read()))\" {} >/dev/null 2>&1 &); fi",
            sock.display()
        );
        let status = Command::new("/bin/sh")
            .arg("-c")
            .arg(&shell_cmd)
            .env("XDG_CACHE_HOME", &xdg_cache)
            .status()
            .expect("/bin/sh must run bootstrap snippet");
        assert!(status.success());

        let ch = wait_channel(&broker, "surf-boot-1");
        let uploaded = ch
            .upload_image(MINIMAL_PNG, "png", Duration::from_secs(10), None, |_| {})
            .unwrap();
        assert_eq!(uploaded.byte_count, MINIMAL_PNG.len());
        assert!(uploaded.remote_path.starts_with(xdg_cache.to_str().unwrap()));

        ch.close();
        broker.stop();
        let _ = std::fs::remove_dir_all(&tmp);
    }
}
