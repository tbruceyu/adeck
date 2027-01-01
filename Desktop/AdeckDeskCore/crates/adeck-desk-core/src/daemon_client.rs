//! Cross-platform unified `AdeckDaemon` HTTP/1.1 + SSE client.
//!
//! Communicates with the local `adeck-daemon` service over authenticated
//! loopback TCP/IP (`127.0.0.1:<port>` with `Authorization: Bearer <token>`,
//! discovered from `<data_dir>/http.endpoint` with a 1s TTL cache and automatic
//! one-shot port-rotation retry), with transparent fallback to the private Unix
//! Domain Socket (`control.sock`) when an explicit socket path is configured or
//! no loopback TCP endpoint is active.

use crate::daemon_paths::AdeckDaemonEndpoint;
use serde::{Deserialize, Serialize};
use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpStream};
#[cfg(unix)]
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use thiserror::Error;

const ENDPOINT_CACHE_TTL: Duration = Duration::from_secs(1);
const POLL_SLICE: Duration = Duration::from_millis(120);
const MAX_ERROR_BODY_BYTES: usize = 8192;

#[derive(Debug, Error)]
pub enum DaemonClientError {
    #[error("Request cancelled")]
    Cancelled,
    #[error("Request timed out")]
    Timeout,
    #[error("AdeckDaemon unavailable: {0}")]
    Unavailable(String),
    #[error("HTTP {status_code}: {message}")]
    Http {
        status_code: u16,
        message: String,
        code: Option<String>,
    },
    #[error("Malformed HTTP response: {0}")]
    Protocol(String),
    #[error("Transport I/O error: {0}")]
    Io(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DaemonHttpResponse {
    pub status_code: u16,
    pub etag: Option<String>,
    pub body: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DaemonSseEvent {
    pub seq: i64,
    pub event_type: String,
    pub raw_json: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedHttpHeaders {
    pub status_code: u16,
    pub is_chunked: bool,
    pub content_length: Option<usize>,
    pub etag: Option<String>,
}

#[derive(Default)]
struct CachedEndpoint {
    endpoint: Option<AdeckDaemonEndpoint>,
    cached_at: Option<Instant>,
}

/// Thread-safe unified `AdeckDaemon` HTTP/1.1 + SSE client.
pub struct AdeckDaemonClient {
    endpoint_file: Option<PathBuf>,
    expected_data_dir: Option<PathBuf>,
    socket_path: Option<PathBuf>,
    endpoint_cache: Mutex<CachedEndpoint>,
}

impl AdeckDaemonClient {
    pub fn new(
        endpoint_file: Option<PathBuf>,
        expected_data_dir: Option<PathBuf>,
        socket_path: Option<PathBuf>,
    ) -> Self {
        Self {
            endpoint_file,
            expected_data_dir,
            socket_path,
            endpoint_cache: Mutex::new(CachedEndpoint::default()),
        }
    }

    pub fn invalidate_endpoint_cache(&self) {
        let mut guard = self.endpoint_cache.lock().unwrap_or_else(|e| e.into_inner());
        guard.endpoint = None;
        guard.cached_at = None;
    }

    /// Resolves the live loopback TCP endpoint (with a 1s TTL + PID liveness cache).
    /// Returns `None` when configured for UDS-only mode (`socket_path` set without
    /// `endpoint_file`) or when no live `http.endpoint` exists.
    pub fn resolve_live_endpoint(&self) -> Option<AdeckDaemonEndpoint> {
        let endpoint_file = self.endpoint_file.as_deref()?;
        let now = Instant::now();
        {
            let guard = self.endpoint_cache.lock().unwrap_or_else(|e| e.into_inner());
            if let (Some(ep), Some(at)) = (&guard.endpoint, guard.cached_at)
                && now.duration_since(at) < ENDPOINT_CACHE_TTL
                && ep.is_process_alive()
            {
                return Some(ep.clone());
            }
        }
        let loaded = AdeckDaemonEndpoint::load_live(
            endpoint_file,
            self.expected_data_dir.as_deref(),
        );
        if let Some(ref ep) = loaded {
            let mut guard = self.endpoint_cache.lock().unwrap_or_else(|e| e.into_inner());
            guard.endpoint = Some(ep.clone());
            guard.cached_at = Some(now);
        }
        loaded
    }

    /// Executes an HTTP/1.1 request against `AdeckDaemon` over loopback TCP
    /// (preferred) or UDS fallback.
    ///
    /// Returns `Ok(response)` for 2xx and `304 Not Modified`, or
    /// `Err(DaemonClientError::Http { .. })` for non-2xx error responses.
    #[allow(clippy::too_many_arguments)]
    pub fn request(
        &self,
        method: &str,
        path: &str,
        extra_headers: &[(String, String)],
        body: Option<&[u8]>,
        timeout: Duration,
        cancel: Option<&AtomicBool>,
        retry_on_transport_reset: bool,
        endpoint_override: Option<&AdeckDaemonEndpoint>,
    ) -> Result<DaemonHttpResponse, DaemonClientError> {
        if is_cancelled(cancel) {
            return Err(DaemonClientError::Cancelled);
        }

        let max_attempts = if retry_on_transport_reset { 2 } else { 1 };
        let resolved_ep = endpoint_override
            .cloned()
            .or_else(|| self.resolve_live_endpoint());

        if let Some(mut ep) = resolved_ep {
            for attempt in 0..max_attempts {
                match self.request_over_tcp(&ep, method, path, extra_headers, body, timeout, cancel)
                {
                    Ok(resp) => return Ok(resp),
                    Err(DaemonClientError::Cancelled) => return Err(DaemonClientError::Cancelled),
                    Err(err @ DaemonClientError::Http { .. }) => return Err(err),
                    Err(err) => {
                        if attempt + 1 < max_attempts && endpoint_override.is_none() {
                            self.invalidate_endpoint_cache();
                            if let Some(refreshed) = self.resolve_live_endpoint() {
                                ep = refreshed;
                                continue;
                            }
                        }
                        return Err(err);
                    }
                }
            }
        }

        #[cfg(unix)]
        if let Some(sock_path) = self.socket_path.as_deref() {
            return self.request_over_uds(
                sock_path,
                method,
                path,
                extra_headers,
                body,
                timeout,
                cancel,
            );
        }

        Err(DaemonClientError::Unavailable(
            "No active AdeckDaemon loopback endpoint or control socket".to_string(),
        ))
    }

    /// Streams Server-Sent Events (`text/event-stream`) from `AdeckDaemon` over
    /// authenticated loopback TCP or UDS fallback, invoking `on_event` for each
    /// completed SSE event until EOF or cooperative cancellation.
    #[allow(clippy::too_many_arguments)]
    pub fn stream_sse<F>(
        &self,
        method: &str,
        path: &str,
        body: Option<&[u8]>,
        initial_seq: i64,
        connect_timeout: Duration,
        cancel: Option<&AtomicBool>,
        endpoint_override: Option<&AdeckDaemonEndpoint>,
        mut on_event: F,
    ) -> Result<(), DaemonClientError>
    where
        F: FnMut(DaemonSseEvent),
    {
        if is_cancelled(cancel) {
            return Err(DaemonClientError::Cancelled);
        }

        let resolved_ep = endpoint_override
            .cloned()
            .or_else(|| self.resolve_live_endpoint());

        if let Some(ep) = resolved_ep {
            let mut stream = connect_loopback_tcp(&ep, connect_timeout)?;
            let mut headers = vec![
                ("Authorization".to_string(), format!("Bearer {}", ep.token)),
                ("Accept".to_string(), "text/event-stream".to_string()),
                ("Cache-Control".to_string(), "no-cache".to_string()),
            ];
            if body.is_some() {
                headers.push(("Content-Type".to_string(), "application/json".to_string()));
            }
            let wire = build_http_request(method, path, &headers, body);
            let _ = stream.set_write_timeout(Some(connect_timeout));
            stream
                .write_all(&wire)
                .map_err(|e| DaemonClientError::Io(e.to_string()))?;
            let _ = stream.set_read_timeout(Some(POLL_SLICE));
            return run_sse_stream_loop(&mut stream, initial_seq, cancel, &mut on_event);
        }

        #[cfg(unix)]
        if let Some(sock_path) = self.socket_path.as_deref() {
            let mut stream = UnixStream::connect(sock_path)
                .map_err(|e| DaemonClientError::Io(e.to_string()))?;
            let mut headers = vec![
                ("Accept".to_string(), "text/event-stream".to_string()),
                ("Cache-Control".to_string(), "no-cache".to_string()),
            ];
            if body.is_some() {
                headers.push(("Content-Type".to_string(), "application/json".to_string()));
            }
            let wire = build_http_request(method, path, &headers, body);
            let _ = stream.set_write_timeout(Some(connect_timeout));
            stream
                .write_all(&wire)
                .map_err(|e| DaemonClientError::Io(e.to_string()))?;
            let _ = stream.set_read_timeout(Some(POLL_SLICE));
            return run_sse_stream_loop(&mut stream, initial_seq, cancel, &mut on_event);
        }

        Err(DaemonClientError::Unavailable(
            "No active AdeckDaemon loopback endpoint or control socket".to_string(),
        ))
    }

    #[allow(clippy::too_many_arguments)]
    fn request_over_tcp(
        &self,
        ep: &AdeckDaemonEndpoint,
        method: &str,
        path: &str,
        extra_headers: &[(String, String)],
        body: Option<&[u8]>,
        timeout: Duration,
        cancel: Option<&AtomicBool>,
    ) -> Result<DaemonHttpResponse, DaemonClientError> {
        let mut stream = connect_loopback_tcp(ep, timeout)?;
        let mut headers = Vec::with_capacity(extra_headers.len() + 2);
        headers.push(("Authorization".to_string(), format!("Bearer {}", ep.token)));
        if body.is_some()
            && !extra_headers
                .iter()
                .any(|(k, _)| k.eq_ignore_ascii_case("content-type"))
        {
            headers.push(("Content-Type".to_string(), "application/json".to_string()));
        }
        headers.extend(extra_headers.iter().cloned());

        let wire = build_http_request(method, path, &headers, body);
        let _ = stream.set_write_timeout(Some(timeout));
        stream
            .write_all(&wire)
            .map_err(|e| DaemonClientError::Io(e.to_string()))?;
        let _ = stream.set_read_timeout(Some(POLL_SLICE));
        read_http_response(&mut stream, method, timeout, cancel)
    }

    #[cfg(unix)]
    #[allow(clippy::too_many_arguments)]
    fn request_over_uds(
        &self,
        socket_path: &Path,
        method: &str,
        path: &str,
        extra_headers: &[(String, String)],
        body: Option<&[u8]>,
        timeout: Duration,
        cancel: Option<&AtomicBool>,
    ) -> Result<DaemonHttpResponse, DaemonClientError> {
        let mut stream = UnixStream::connect(socket_path)
            .map_err(|e| DaemonClientError::Io(e.to_string()))?;
        let mut headers = Vec::with_capacity(extra_headers.len() + 1);
        if body.is_some()
            && !extra_headers
                .iter()
                .any(|(k, _)| k.eq_ignore_ascii_case("content-type"))
        {
            headers.push(("Content-Type".to_string(), "application/json".to_string()));
        }
        headers.extend(extra_headers.iter().cloned());

        let wire = build_http_request(method, path, &headers, body);
        let _ = stream.set_write_timeout(Some(timeout));
        stream
            .write_all(&wire)
            .map_err(|e| DaemonClientError::Io(e.to_string()))?;
        let _ = stream.set_read_timeout(Some(POLL_SLICE));
        read_http_response(&mut stream, method, timeout, cancel)
    }
}

fn connect_loopback_tcp(
    ep: &AdeckDaemonEndpoint,
    timeout: Duration,
) -> Result<TcpStream, DaemonClientError> {
    let addr: SocketAddr = if ep.host == "::1" {
        SocketAddr::from(([0, 0, 0, 0, 0, 0, 0, 1], ep.port))
    } else {
        SocketAddr::from(([127, 0, 0, 1], ep.port))
    };
    let stream = TcpStream::connect_timeout(&addr, timeout)
        .map_err(|e| DaemonClientError::Io(e.to_string()))?;
    let _ = stream.set_nodelay(true);
    Ok(stream)
}

fn is_cancelled(cancel: Option<&AtomicBool>) -> bool {
    cancel.is_some_and(|c| c.load(Ordering::Relaxed))
}

pub fn build_http_request(
    method: &str,
    path: &str,
    headers: &[(String, String)],
    body: Option<&[u8]>,
) -> Vec<u8> {
    let normalized_path = if path.starts_with('/') {
        path.to_string()
    } else {
        format!("/{path}")
    };
    let mut head = format!(
        "{method} {normalized_path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
    );
    for (name, value) in headers {
        head.push_str(name);
        head.push_str(": ");
        head.push_str(value);
        head.push_str("\r\n");
    }
    if let Some(b) = body {
        head.push_str(&format!("Content-Length: {}\r\n", b.len()));
    }
    head.push_str("\r\n");
    let mut out = head.into_bytes();
    if let Some(b) = body {
        out.extend_from_slice(b);
    }
    out
}

pub fn parse_http_headers(header_bytes: &[u8]) -> Result<ParsedHttpHeaders, DaemonClientError> {
    let text = std::str::from_utf8(header_bytes)
        .map_err(|_| DaemonClientError::Protocol("Non-UTF8 HTTP headers".to_string()))?;
    let mut lines = text.split("\r\n");
    let status_line = lines
        .next()
        .ok_or_else(|| DaemonClientError::Protocol("Missing HTTP status line".to_string()))?;
    let mut parts = status_line.splitn(3, ' ');
    let _version = parts.next();
    let code_str = parts
        .next()
        .ok_or_else(|| DaemonClientError::Protocol("Missing HTTP status code".to_string()))?;
    let status_code: u16 = code_str
        .parse()
        .map_err(|_| DaemonClientError::Protocol(format!("Invalid status code: {code_str}")))?;

    let mut is_chunked = false;
    let mut content_length = None;
    let mut etag = None;

    for line in lines {
        let Some(colon) = line.find(':') else {
            continue;
        };
        let key = line[..colon].trim().to_ascii_lowercase();
        let val = line[colon + 1..].trim();
        match key.as_str() {
            "transfer-encoding" => {
                if val.to_ascii_lowercase().contains("chunked") {
                    is_chunked = true;
                }
            }
            "content-length" => {
                if let Ok(n) = val.parse::<usize>() {
                    content_length = Some(n);
                }
            }
            "etag" if !val.is_empty() => {
                etag = Some(val.to_string());
            }
            _ => {}
        }
    }

    Ok(ParsedHttpHeaders {
        status_code,
        is_chunked,
        content_length,
        etag,
    })
}

pub fn decode_chunked_body(raw: &[u8]) -> Result<Vec<u8>, DaemonClientError> {
    let mut decoder = IncrementalChunkedDecoder::default();
    let out = decoder.append(raw)?;
    Ok(out)
}

#[derive(Default)]
pub struct IncrementalChunkedDecoder {
    buf: Vec<u8>,
    state: ChunkState,
    finished: bool,
}

#[derive(Default)]
enum ChunkState {
    #[default]
    SizeLine,
    Data(usize),
    TrailingCrlf,
    Done,
}

impl IncrementalChunkedDecoder {
    pub fn is_finished(&self) -> bool {
        self.finished
    }

    pub fn append(&mut self, incoming: &[u8]) -> Result<Vec<u8>, DaemonClientError> {
        if !incoming.is_empty() {
            self.buf.extend_from_slice(incoming);
        }
        let mut out = Vec::new();
        loop {
            match self.state {
                ChunkState::Done => {
                    self.finished = true;
                    break;
                }
                ChunkState::SizeLine => {
                    let Some(pos) = find_crlf(&self.buf) else {
                        break;
                    };
                    let size_line = std::str::from_utf8(&self.buf[..pos])
                        .map_err(|_| DaemonClientError::Protocol("Invalid chunk size".to_string()))?;
                    let hex_part = size_line.split(';').next().unwrap_or("").trim();
                    let size = usize::from_str_radix(hex_part, 16).map_err(|_| {
                        DaemonClientError::Protocol(format!("Invalid chunk size hex: {hex_part}"))
                    })?;
                    self.buf.drain(..pos + 2);
                    if size == 0 {
                        self.state = ChunkState::Done;
                        self.finished = true;
                        break;
                    }
                    self.state = ChunkState::Data(size);
                }
                ChunkState::Data(needed) => {
                    if self.buf.len() < needed {
                        break;
                    }
                    out.extend_from_slice(&self.buf[..needed]);
                    self.buf.drain(..needed);
                    self.state = ChunkState::TrailingCrlf;
                }
                ChunkState::TrailingCrlf => {
                    if self.buf.len() < 2 {
                        break;
                    }
                    if &self.buf[..2] != b"\r\n" {
                        return Err(DaemonClientError::Protocol(
                            "Expected CRLF after chunk data".to_string(),
                        ));
                    }
                    self.buf.drain(..2);
                    self.state = ChunkState::SizeLine;
                }
            }
        }
        Ok(out)
    }
}

pub struct SseStreamDecoder {
    pending: Vec<u8>,
    current_id: i64,
    current_event: String,
    data_lines: Vec<String>,
}

impl SseStreamDecoder {
    pub fn new(initial_seq: i64) -> Self {
        Self {
            pending: Vec::new(),
            current_id: initial_seq,
            current_event: String::new(),
            data_lines: Vec::new(),
        }
    }

    pub fn append(&mut self, bytes: &[u8]) -> Vec<DaemonSseEvent> {
        if bytes.is_empty() {
            return Vec::new();
        }
        self.pending.extend_from_slice(bytes);
        let mut emitted = Vec::new();
        while let Some(nl) = self.pending.iter().position(|&b| b == b'\n') {
            let mut line_bytes = &self.pending[..nl];
            if line_bytes.ends_with(b"\r") {
                line_bytes = &line_bytes[..line_bytes.len() - 1];
            }
            let line = String::from_utf8_lossy(line_bytes).into_owned();
            self.pending.drain(..=nl);

            if line.is_empty() {
                if !self.data_lines.is_empty() {
                    let payload = self.data_lines.join("\n");
                    let event_type = if self.current_event.is_empty() {
                        "message".to_string()
                    } else {
                        std::mem::take(&mut self.current_event)
                    };
                    self.data_lines.clear();
                    emitted.push(DaemonSseEvent {
                        seq: self.current_id,
                        event_type,
                        raw_json: payload,
                    });
                }
                continue;
            }
            if line.starts_with(':') {
                continue;
            }
            if let Some(raw_id) = line.strip_prefix("id:") {
                if let Ok(parsed) = raw_id.trim().parse::<i64>() {
                    self.current_id = parsed;
                }
            } else if let Some(raw_ev) = line.strip_prefix("event:") {
                self.current_event = raw_ev.trim().to_string();
            } else if let Some(raw_data) = line.strip_prefix("data:") {
                let value = raw_data.strip_prefix(' ').unwrap_or(raw_data);
                self.data_lines.push(value.to_string());
            }
        }
        emitted
    }

    pub fn finish(&mut self) -> Vec<DaemonSseEvent> {
        let mut emitted = Vec::new();
        if !self.pending.is_empty() {
            let mut line_bytes = self.pending.as_slice();
            if line_bytes.ends_with(b"\r") {
                line_bytes = &line_bytes[..line_bytes.len() - 1];
            }
            let line = String::from_utf8_lossy(line_bytes).into_owned();
            self.pending.clear();
            if let Some(raw_data) = line.strip_prefix("data:") {
                let value = raw_data.strip_prefix(' ').unwrap_or(raw_data);
                self.data_lines.push(value.to_string());
            }
        }
        if !self.data_lines.is_empty() {
            let payload = self.data_lines.join("\n");
            let event_type = if self.current_event.is_empty() {
                "message".to_string()
            } else {
                std::mem::take(&mut self.current_event)
            };
            self.data_lines.clear();
            emitted.push(DaemonSseEvent {
                seq: self.current_id,
                event_type,
                raw_json: payload,
            });
        }
        emitted
    }
}

fn read_http_response<R: Read>(
    reader: &mut R,
    method: &str,
    timeout: Duration,
    cancel: Option<&AtomicBool>,
) -> Result<DaemonHttpResponse, DaemonClientError> {
    let deadline = Instant::now() + timeout;
    let mut raw_buf = Vec::new();
    let mut parsed_headers: Option<ParsedHttpHeaders> = None;
    let mut header_end: Option<usize> = None;
    let mut chunk_decoder = IncrementalChunkedDecoder::default();
    let mut decoded_body = Vec::new();
    let mut scratch = [0u8; 16_384];

    loop {
        if is_cancelled(cancel) {
            return Err(DaemonClientError::Cancelled);
        }
        if Instant::now() >= deadline {
            return Err(DaemonClientError::Timeout);
        }
        match reader.read(&mut scratch) {
            Ok(0) => break,
            Ok(n) => {
                if parsed_headers.is_none() {
                    raw_buf.extend_from_slice(&scratch[..n]);
                    if let Some(pos) = find_double_crlf(&raw_buf) {
                        let headers = parse_http_headers(&raw_buf[..pos])?;
                        let body_start = pos + 4;
                        let remainder = raw_buf[body_start..].to_vec();
                        header_end = Some(body_start);
                        let no_body = method.eq_ignore_ascii_case("HEAD")
                            || headers.status_code == 204
                            || headers.status_code == 304;
                        if headers.is_chunked {
                            let part = chunk_decoder.append(&remainder)?;
                            decoded_body.extend_from_slice(&part);
                            let done = chunk_decoder.is_finished();
                            parsed_headers = Some(headers);
                            if no_body || done {
                                break;
                            }
                        } else {
                            let expected = headers.content_length;
                            parsed_headers = Some(headers);
                            if no_body {
                                break;
                            }
                            if let Some(exp) = expected
                                && raw_buf.len() - body_start >= exp
                            {
                                break;
                            }
                        }
                    }
                } else if let Some(ref headers) = parsed_headers {
                    if headers.is_chunked {
                        let part = chunk_decoder.append(&scratch[..n])?;
                        decoded_body.extend_from_slice(&part);
                        if chunk_decoder.is_finished() {
                            break;
                        }
                    } else {
                        raw_buf.extend_from_slice(&scratch[..n]);
                        if let (Some(start), Some(exp)) = (header_end, headers.content_length)
                            && raw_buf.len() - start >= exp
                        {
                            break;
                        }
                    }
                }
            }
            Err(err)
                if matches!(
                    err.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut | io::ErrorKind::Interrupted
                ) =>
            {
                continue;
            }
            Err(err) => return Err(DaemonClientError::Io(err.to_string())),
        }
    }

    let headers = parsed_headers
        .ok_or_else(|| DaemonClientError::Protocol("Empty HTTP response".to_string()))?;
    let body_bytes = if headers.is_chunked {
        decoded_body
    } else if let Some(start) = header_end {
        let slice = &raw_buf[start..];
        if let Some(exp) = headers.content_length {
            slice[..slice.len().min(exp)].to_vec()
        } else {
            slice.to_vec()
        }
    } else {
        Vec::new()
    };

    if (200..300).contains(&headers.status_code) || headers.status_code == 304 {
        Ok(DaemonHttpResponse {
            status_code: headers.status_code,
            etag: headers.etag,
            body: body_bytes,
        })
    } else {
        let (message, code) = extract_error_details(headers.status_code, &body_bytes);
        Err(DaemonClientError::Http {
            status_code: headers.status_code,
            message,
            code,
        })
    }
}

fn run_sse_stream_loop<R: Read, F: FnMut(DaemonSseEvent)>(
    reader: &mut R,
    initial_seq: i64,
    cancel: Option<&AtomicBool>,
    on_event: &mut F,
) -> Result<(), DaemonClientError> {
    let mut header_buf = Vec::new();
    let mut parsed_headers: Option<ParsedHttpHeaders> = None;
    let mut chunk_decoder = IncrementalChunkedDecoder::default();
    let mut sse_decoder = SseStreamDecoder::new(initial_seq);
    let mut scratch = [0u8; 8192];

    while !is_cancelled(cancel) {
        match reader.read(&mut scratch) {
            Ok(0) => break,
            Ok(n) => {
                let incoming = &scratch[..n];
                if parsed_headers.is_none() {
                    header_buf.extend_from_slice(incoming);
                    if let Some(pos) = find_double_crlf(&header_buf) {
                        let headers = parse_http_headers(&header_buf[..pos])?;
                        let remainder = header_buf[pos + 4..].to_vec();
                        header_buf.clear();

                        if !(200..300).contains(&headers.status_code) {
                            let mut err_raw = remainder;
                            if let Some(exp) = headers.content_length {
                                while err_raw.len() < exp.min(MAX_ERROR_BODY_BYTES)
                                    && !is_cancelled(cancel)
                                {
                                    match reader.read(&mut scratch) {
                                        Ok(0) => break,
                                        Ok(m) => err_raw.extend_from_slice(&scratch[..m]),
                                        Err(e)
                                            if matches!(
                                                e.kind(),
                                                io::ErrorKind::WouldBlock
                                                    | io::ErrorKind::TimedOut
                                                    | io::ErrorKind::Interrupted
                                            ) =>
                                        {
                                            break;
                                        }
                                        Err(_) => break,
                                    }
                                }
                            }
                            let decoded_err = if headers.is_chunked {
                                decode_chunked_body(&err_raw).unwrap_or(err_raw)
                            } else {
                                err_raw
                            };
                            let (message, code) =
                                extract_error_details(headers.status_code, &decoded_err);
                            return Err(DaemonClientError::Http {
                                status_code: headers.status_code,
                                message,
                                code,
                            });
                        }

                        if !remainder.is_empty() {
                            let decoded = if headers.is_chunked {
                                chunk_decoder.append(&remainder)?
                            } else {
                                remainder
                            };
                            for ev in sse_decoder.append(&decoded) {
                                on_event(ev);
                            }
                            if headers.is_chunked && chunk_decoder.is_finished() {
                                parsed_headers = Some(headers);
                                break;
                            }
                        }
                        parsed_headers = Some(headers);
                    }
                } else if let Some(ref headers) = parsed_headers {
                    let decoded = if headers.is_chunked {
                        chunk_decoder.append(incoming)?
                    } else {
                        incoming.to_vec()
                    };
                    for ev in sse_decoder.append(&decoded) {
                        on_event(ev);
                    }
                    if headers.is_chunked && chunk_decoder.is_finished() {
                        break;
                    }
                }
            }
            Err(err)
                if matches!(
                    err.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut | io::ErrorKind::Interrupted
                ) =>
            {
                continue;
            }
            Err(err) => {
                if is_cancelled(cancel) {
                    return Ok(());
                }
                return Err(DaemonClientError::Io(err.to_string()));
            }
        }
    }

    if is_cancelled(cancel) {
        return Ok(());
    }
    if parsed_headers.is_none() {
        return Err(DaemonClientError::Protocol(
            "SSE connection closed before HTTP headers".to_string(),
        ));
    }
    for ev in sse_decoder.finish() {
        on_event(ev);
    }
    Ok(())
}

fn extract_error_details(status_code: u16, body: &[u8]) -> (String, Option<String>) {
    if let Ok(json) = serde_json::from_slice::<serde_json::Value>(body) {
        let msg = json
            .get("error")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let code = json
            .get("code")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        if let Some(m) = msg {
            return (m, code);
        }
        if code.is_some() {
            return (format!("HTTP {status_code}"), code);
        }
    }
    let text = String::from_utf8_lossy(body).trim().to_string();
    if !text.is_empty() && text.len() <= 512 {
        (text, None)
    } else {
        (format!("HTTP {status_code}"), None)
    }
}

fn find_crlf(buf: &[u8]) -> Option<usize> {
    buf.windows(2).position(|w| w == b"\r\n")
}

fn find_double_crlf(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::sync::Arc;
    use std::thread;

    #[test]
    fn loopback_tcp_request_etag_error_and_sse_streaming() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let token = "test-bearer-token-123";

        let root = std::env::temp_dir().join(format!("adeck-dc-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        let ep_file = root.join("http.endpoint");
        let ep = AdeckDaemonEndpoint {
            url: format!("http://127.0.0.1:{port}"),
            host: "127.0.0.1".to_string(),
            port,
            token: token.to_string(),
            pid: std::process::id() as i32,
            data_dir: root.to_string_lossy().to_string(),
        };
        std::fs::write(&ep_file, serde_json::to_vec(&ep).unwrap()).unwrap();

        let server = thread::spawn(move || {
            for _ in 0..3 {
                let (mut sock, _) = listener.accept().unwrap();
                let mut req_buf = [0u8; 4096];
                let n = sock.read(&mut req_buf).unwrap();
                let req_str = String::from_utf8_lossy(&req_buf[..n]);
                assert!(req_str.contains(&format!("Authorization: Bearer {token}")));

                if req_str.starts_with("GET /v1/health") {
                    let body = r#"{"ok":true}"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nETag: \"v1\"\r\nContent-Length: {}\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    sock.write_all(resp.as_bytes()).unwrap();
                } else if req_str.starts_with("POST /v1/fail") {
                    let body = r#"{"error":"boom","code":"E_TEST"}"#;
                    let resp = format!(
                        "HTTP/1.1 409 Conflict\r\nContent-Length: {}\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    sock.write_all(resp.as_bytes()).unwrap();
                } else if req_str.starts_with("GET /v1/events/stream") {
                    let chunk1 = "id: 10\nevent: delta\ndata: {\"text\":\"hi\"}\n\n";
                    let chunk2 = ": keepalive\nid: 11\nevent: done\ndata: {\"ok\":true}\n\n";
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: text/event-stream\r\n\r\n{:x}\r\n{}\r\n{:x}\r\n{}\r\n0\r\n\r\n",
                        chunk1.len(),
                        chunk1,
                        chunk2.len(),
                        chunk2
                    );
                    sock.write_all(resp.as_bytes()).unwrap();
                }
            }
        });

        let client = AdeckDaemonClient::new(Some(ep_file), Some(root.clone()), None);
        let ok = client
            .request("GET", "/v1/health", &[], None, Duration::from_secs(3), None, true, None)
            .unwrap();
        assert_eq!(ok.status_code, 200);
        assert_eq!(ok.etag.as_deref(), Some("\"v1\""));
        assert_eq!(ok.body, br#"{"ok":true}"#);

        let err = client
            .request(
                "POST",
                "/v1/fail",
                &[],
                Some(b"{}"),
                Duration::from_secs(3),
                None,
                false,
                None,
            )
            .unwrap_err();
        match err {
            DaemonClientError::Http {
                status_code,
                message,
                code,
            } => {
                assert_eq!(status_code, 409);
                assert_eq!(message, "boom");
                assert_eq!(code.as_deref(), Some("E_TEST"));
            }
            other => panic!("unexpected error: {other:?}"),
        }

        let mut events = Vec::new();
        client
            .stream_sse(
                "GET",
                "/v1/events/stream?since_seq=0",
                None,
                0,
                Duration::from_secs(3),
                None,
                None,
                |ev| events.push(ev),
            )
            .unwrap();
        assert_eq!(events.len(), 2);
        assert_eq!(events[0].seq, 10);
        assert_eq!(events[0].event_type, "delta");
        assert_eq!(events[0].raw_json, r#"{"text":"hi"}"#);
        assert_eq!(events[1].seq, 11);
        assert_eq!(events[1].event_type, "done");

        server.join().unwrap();
        let _ = std::fs::remove_dir_all(&root);
    }

    #[cfg(unix)]
    #[test]
    fn uds_chunked_request_and_cancellation() {
        use std::os::unix::net::UnixListener;

        let sock_path =
            std::env::temp_dir().join(format!("adk-dc-uds-{}.sock", std::process::id()));
        let _ = std::fs::remove_file(&sock_path);
        let listener = UnixListener::bind(&sock_path).unwrap();

        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 2048];
            let _ = stream.read(&mut buf);
            let resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n";
            stream.write_all(resp.as_bytes()).unwrap();
        });

        let client = AdeckDaemonClient::new(None, None, Some(sock_path.clone()));
        let resp = client
            .request(
                "GET",
                "/v1/ping",
                &[],
                None,
                Duration::from_secs(3),
                None,
                false,
                None,
            )
            .unwrap();
        assert_eq!(resp.status_code, 200);
        assert_eq!(resp.body, b"hello world");

        let cancelled = Arc::new(AtomicBool::new(true));
        let err = client
            .request(
                "GET",
                "/v1/ping",
                &[],
                None,
                Duration::from_secs(3),
                Some(&cancelled),
                false,
                None,
            )
            .unwrap_err();
        assert!(matches!(err, DaemonClientError::Cancelled));

        server.join().unwrap();
        let _ = std::fs::remove_file(&sock_path);
    }
}
