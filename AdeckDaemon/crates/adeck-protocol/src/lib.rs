//! Shared wire protocol definitions, constants, framing, E2EE v2 crypto,
//! and splice relay admission budgets shared by `adeck-daemon` and
//! `adeck-gateway` so host and server gateway stay strictly in sync at compile time.

pub mod client_policy;
pub mod e2ee;
pub mod floating_bubble;
pub mod remote_title;
pub mod stream_buffer;

use anyhow::{Result, bail};
use bytes::Bytes;

pub const MAX_WS_MESSAGE_BYTES: usize = 400_000;
pub const MAX_P2P_FRAME_BYTES: usize = 2 * 1024 * 1024;
pub const P2P_CHUNK_BYTES: usize = 12_000;
pub const MAX_PENDING_COMMANDS: usize = 128;
pub const MAX_FILE_CONNECTIONS_PER_DEVICE: usize = 8;
pub const MAX_DEVICE_CONNECTIONS_PER_DEVICE: usize = 8;
pub const HOST_HEARTBEAT_TIMEOUT_SECS: u64 = 15;

// Orca-aligned dedicated splice data channel limits & budgets.
pub const MAX_SPLICE_FRAME_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_EARLY_E2EE_BYTES: usize = 4096;
pub const MAX_SPLICES_PER_DEVICE: usize = 32;
pub const SPLICE_ATTACH_DEADLINE_MS: u64 = 10_000;
pub const SPLICE_FIRST_FRAME_DEADLINE_MS: u64 = 5_000;
pub const SPLICE_IDLE_TIMEOUT_SECS: u64 = 600;
pub const SPLICE_KEEPALIVE_INTERVAL_SECS: u64 = 20;
pub const SPLICE_HIGH_WATER_BYTES: usize = 256 * 1024;
pub const SPLICE_HARD_QUEUED_BYTES: usize = 4 * 1024 * 1024;
pub const SPLICE_HARD_QUEUED_FRAMES: usize = 2_048;
pub const MAX_PROCESS_QUEUED_BYTES: usize = 64 * 1024 * 1024;
pub const SPLICE_QUEUED_FRAME_OVERHEAD_BYTES: usize = 64;
pub const SPLICE_WEDGED_TIMEOUT_MS: u64 = 10_000;
pub const SPLICE_MIN_DRAIN_BYTES_PER_SEC: usize = 64 * 1024;

// Orca-aligned typed WebSocket close codes for dedicated splice channels.
pub const SPLICE_CLOSE_BAD_CREDENTIAL: u16 = 4401;
pub const SPLICE_CLOSE_HOST_OFFLINE: u16 = 4404;
pub const SPLICE_CLOSE_PEER_DROPPED: u16 = 4408;
pub const SPLICE_CLOSE_CONFLICT: u16 = 4409;
pub const SPLICE_CLOSE_LIMIT_EXCEEDED: u16 = 4429;
pub const SPLICE_CLOSE_DRAINING: u16 = 4503;

pub const HOST_PLATFORMS: &[&str] = &["macos", "linux", "daemon"];

pub const ADECK_DAEMON_HOST_CAPABILITIES: &[&str] = &[
    "bots_v1",
    "adeck_daemon_v1",
    "mounted_agents_v1",
    "device_p2p_v1",
    "device_e2ee_v2",
    "terminal_stream_v1",
    "files_v1",
    "agent_detail_v1",
    "e2ee_splice_v2",
    "e2ee_p2p_v2",
];

pub const BOT_HOST_FRAME_TYPES: &[&str] = &[
    "bot_run_accepted",
    "bot_session_update",
    "bot_output",
    "bot_action_update",
    "bot_run_finished",
    "bot_run_failed",
    "bot_run_canceled",
];

pub const COMMAND_RESULT_TYPES: &[&str] = &[
    "command_result",
    "agent_command_result",
    "directory_result",
    "agent_sessions_result",
    "agent_detail_result",
    "file_list_result",
    "file_stat_result",
    "file_chunk_result",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConnectionKind {
    Terminal,
    Files,
    Device,
}

impl ConnectionKind {
    /// Returns true if `payload_type` is permitted to flow over a `ws_relay`
    /// frame in the given direction (`from_host == true` means host -> mobile).
    pub fn allows_relay_payload(self, from_host: bool, payload_type: &str) -> bool {
        match (self, from_host) {
            (ConnectionKind::Files, true) => matches!(payload_type, "chunk_data" | "chunk_error"),
            (ConnectionKind::Files, false) => matches!(payload_type, "read_chunk" | "cancel_reads"),
            (ConnectionKind::Terminal, true) => matches!(
                payload_type,
                "snapshot" | "delta" | "resumed" | "ended" | "ack" | "error"
            ),
            (ConnectionKind::Terminal, false) => {
                matches!(payload_type, "input" | "resize" | "sync" | "resume" | "output_ack")
            }
            (ConnectionKind::Device, true) => matches!(
                payload_type,
                "rpc_response" | "event" | "snapshot" | "delta" | "resumed" | "ended" | "ack" | "error" | "pong"
            ),
            (ConnectionKind::Device, false) => matches!(
                payload_type,
                "rpc_request"
                    | "subscribe"
                    | "unsubscribe"
                    | "terminal_attach"
                    | "terminal_detach"
                    | "input"
                    | "resize"
                    | "sync"
                    | "resume"
                    | "output_ack"
                    | "ping"
            ),
        }
    }
}

pub fn is_host_platform(platform: &str) -> bool {
    HOST_PLATFORMS.contains(&platform)
}

pub fn is_bot_host_frame(kind: &str) -> bool {
    BOT_HOST_FRAME_TYPES.contains(&kind)
}

pub fn is_command_result_type(kind: &str) -> bool {
    COMMAND_RESULT_TYPES.contains(&kind)
}

/// Encode a complete message into the 4-byte big-endian length header +
/// `<= P2P_CHUNK_BYTES` binary chunks compatible with macOS/iOS `RemotePeer.swift`.
pub fn encode_framed_chunks(payload: &[u8]) -> Result<Vec<Bytes>> {
    if payload.is_empty() || payload.len() > MAX_P2P_FRAME_BYTES {
        bail!("frame payload size {} out of bounds", payload.len());
    }
    let len_header = (payload.len() as u32).to_be_bytes();
    let mut chunks = Vec::with_capacity(1 + payload.len().div_ceil(P2P_CHUNK_BYTES));
    chunks.push(Bytes::copy_from_slice(&len_header));
    for slice in payload.chunks(P2P_CHUNK_BYTES) {
        chunks.push(Bytes::copy_from_slice(slice));
    }
    Ok(chunks)
}

/// Reassembles length-prefixed binary DataChannel chunks back into complete payloads.
pub struct FrameReassembler {
    max_frame_bytes: usize,
    expected_size: Option<usize>,
    buffer: Vec<u8>,
    closed: bool,
}

impl Default for FrameReassembler {
    fn default() -> Self {
        Self::new_with_limit(MAX_P2P_FRAME_BYTES)
    }
}

impl FrameReassembler {
    pub fn new_with_limit(max_frame_bytes: usize) -> Self {
        Self {
            max_frame_bytes: max_frame_bytes.max(1),
            expected_size: None,
            buffer: Vec::new(),
            closed: false,
        }
    }

    pub fn reset_and_close(&mut self) {
        self.closed = true;
        self.expected_size = None;
        self.buffer.clear();
        self.buffer.shrink_to_fit();
    }

    pub fn push(&mut self, data: &[u8]) -> Result<Option<Vec<u8>>> {
        if self.closed {
            return Ok(None);
        }
        if self.expected_size.is_none() {
            if data.len() != 4 {
                bail!("expected 4-byte length prefix, got {} bytes", data.len());
            }
            let size = u32::from_be_bytes([data[0], data[1], data[2], data[3]]) as usize;
            if size == 0 || size > self.max_frame_bytes {
                bail!("invalid frame length {size}");
            }
            self.expected_size = Some(size);
            self.buffer.clear();
            let reserve = size.min(262_144);
            if self.buffer.capacity() < reserve {
                self.buffer.reserve(reserve - self.buffer.len());
            }
            return Ok(None);
        }

        let expected = self.expected_size.unwrap();
        self.buffer.extend_from_slice(data);
        if self.buffer.len() == expected {
            self.expected_size = None;
            let complete = std::mem::take(&mut self.buffer);
            return Ok(Some(complete));
        }
        if self.buffer.len() > expected {
            self.expected_size = None;
            self.buffer.clear();
            bail!("frame payload exceeded declared length {expected}");
        }
        Ok(None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn framing_round_trip_matches_swift_wire_format() {
        let payload = vec![b'x'; 25_000];
        let chunks = encode_framed_chunks(&payload).unwrap();
        assert_eq!(chunks.len(), 4);
        assert_eq!(&chunks[0][..], &(25_000u32).to_be_bytes());
        assert_eq!(chunks[1].len(), 12_000);
        assert_eq!(chunks[2].len(), 12_000);
        assert_eq!(chunks[3].len(), 1_000);

        let mut reassembler = FrameReassembler::default();
        assert!(reassembler.push(&chunks[0]).unwrap().is_none());
        assert!(reassembler.push(&chunks[1]).unwrap().is_none());
        assert!(reassembler.push(&chunks[2]).unwrap().is_none());
        let out = reassembler.push(&chunks[3]).unwrap().unwrap();
        assert_eq!(out, payload);
    }

    #[test]
    fn relay_payload_direction_allowlists_are_enforced() {
        assert!(ConnectionKind::Device.allows_relay_payload(false, "rpc_request"));
        assert!(!ConnectionKind::Device.allows_relay_payload(false, "rpc_response"));
        assert!(ConnectionKind::Device.allows_relay_payload(true, "rpc_response"));
        assert!(!ConnectionKind::Device.allows_relay_payload(true, "rpc_request"));
        assert!(ConnectionKind::Terminal.allows_relay_payload(true, "snapshot"));
        assert!(ConnectionKind::Terminal.allows_relay_payload(false, "input"));
    }
}
