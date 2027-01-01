//! Pure-Rust WebRTC P2P DataChannel peer wire-compatible with Adeck macOS, iOS, and Web.
//!
//! Transport framing on ordered DataChannels (`adeck-terminal-v1`, `adeck-files-v1`, `adeck-device-v1`):
//! - First binary message: 4-byte big-endian `u32` payload length (`1..=350_000`)
//! - Subsequent binary messages: chunks of at most `12_000` bytes until the full payload is assembled
//!
//! End-to-End Encryption (`adeck-e2ee/v2`, `context.transport = "p2p"`):
//! - Msg 1 (Client -> Host): UTF-8 JSON `e2ee_hello`
//! - Msg 2 (Host -> Client): UTF-8 JSON `e2ee_ready`
//! - Msg 3 (Client -> Host): UTF-8 Base64 counter-0 `e2ee_confirm` ciphertext
//! - Msg 4 (Host -> Client): UTF-8 Base64 counter-0 `e2ee_confirmed` ciphertext
//! - Post-handshake (counter >= 1): raw AES-256-GCM binary frames (`[12B IV][16B Tag][Ciphertext]`,
//!   `payload_kind = Binary`) carrying UTF-8 JSON payloads with +28B flat overhead and zero Base64 bloat.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use adeck_protocol::e2ee::{
    E2EE_V2_AES_GCM_IV_LEN, E2EE_V2_AES_GCM_TAG_LEN, E2eeKeypair, E2eeV2Context, E2eeV2Hello,
    HostE2eeV2Session,
};
use adeck_protocol::{FrameReassembler, MAX_P2P_FRAME_BYTES, encode_framed_chunks};
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use tokio::sync::{Mutex, mpsc};
use tracing::debug;
use webrtc::api::setting_engine::SettingEngine;
use webrtc::api::{API, APIBuilder};
use webrtc::data_channel::RTCDataChannel;
use webrtc::data_channel::data_channel_message::DataChannelMessage;
use webrtc::ice::mdns::MulticastDnsMode;
use webrtc::ice_transport::ice_candidate::{RTCIceCandidate, RTCIceCandidateInit};
use webrtc::ice_transport::ice_connection_state::RTCIceConnectionState;
use webrtc::ice_transport::ice_server::RTCIceServer;
use webrtc::peer_connection::RTCPeerConnection;
use webrtc::peer_connection::configuration::RTCConfiguration;
use webrtc::peer_connection::sdp::session_description::RTCSessionDescription;

static SHARED_WEBRTC_API: OnceLock<API> = OnceLock::new();

fn shared_webrtc_api() -> &'static API {
    SHARED_WEBRTC_API.get_or_init(|| {
        let mut settings = SettingEngine::default();
        // Disable mDNS `.local` candidate querying/gathering: Adeck exchanges direct/STUN/TURN
        // candidates over authenticated signaling and does not need per-peer UDP *:5353 sockets.
        settings.set_ice_multicast_dns_mode(MulticastDnsMode::Disabled);
        APIBuilder::new().with_setting_engine(settings).build()
    })
}

const MAX_QUEUED_CANDIDATES: usize = 128;
const P2P_E2EE_HANDSHAKE_TIMEOUT_SECS: u64 = 15;
const P2P_E2EE_FRAME_OVERHEAD: usize = E2EE_V2_AES_GCM_IV_LEN + E2EE_V2_AES_GCM_TAG_LEN;

/// Events emitted by a live WebRTC peer to its owning session task.
#[derive(Debug)]
pub enum PeerEvent {
    Signal(Value),
    Open,
    Message(Value),
    Binary(Vec<u8>),
    Failure(String),
}

/// Deterministic outcome produced by the host-side E2EE v2 P2P state machine.
#[derive(Debug)]
enum P2pHostIncoming {
    /// Reply with `e2ee_ready` JSON bytes and wait for counter-0 `e2ee_confirm`.
    SendHandshakeReply(Vec<u8>),
    /// Reply with counter-0 `e2ee_confirmed` ciphertext bytes; channel is now ready.
    Confirmed { reply: Vec<u8> },
    /// Decrypted application payload.
    Plaintext(Vec<u8>),
    /// Single decrypt failure below the consecutive-failure abort threshold.
    DecryptWarning,
}

enum P2pHostE2eeState {
    AwaitingHello {
        expected_ctx: E2eeV2Context,
        host_keypair: Arc<E2eeKeypair>,
    },
    AwaitingConfirm {
        session: HostE2eeV2Session,
    },
    Ready {
        session: HostE2eeV2Session,
    },
}

impl P2pHostE2eeState {
    fn new(device_id: String, connection_id: String, host_keypair: Arc<E2eeKeypair>) -> Self {
        Self::AwaitingHello {
            expected_ctx: E2eeV2Context::p2p(device_id, connection_id),
            host_keypair,
        }
    }

    fn is_ready(&self) -> bool {
        matches!(self, Self::Ready { .. })
    }

    fn handle_incoming(&mut self, data: &[u8]) -> Result<P2pHostIncoming> {
        let current = std::mem::replace(
            self,
            Self::AwaitingHello {
                expected_ctx: E2eeV2Context::p2p("", ""),
                host_keypair: Arc::new(E2eeKeypair::from_secret_bytes([1u8; 32])),
            },
        );
        match current {
            Self::AwaitingHello {
                expected_ctx,
                host_keypair,
            } => {
                let hello: E2eeV2Hello = match serde_json::from_slice(data) {
                    Ok(h) => h,
                    Err(err) => {
                        *self = Self::AwaitingHello {
                            expected_ctx,
                            host_keypair,
                        };
                        bail!("invalid p2p e2ee_hello: {err}");
                    }
                };
                let session = match HostE2eeV2Session::accept_hello(
                    &hello,
                    &host_keypair,
                    &expected_ctx,
                ) {
                    Ok(s) => s,
                    Err(err) => {
                        *self = Self::AwaitingHello {
                            expected_ctx,
                            host_keypair,
                        };
                        bail!("p2p e2ee_hello rejected: {err}");
                    }
                };
                let ready_bytes = serde_json::to_vec(&session.ready)?;
                *self = Self::AwaitingConfirm { session };
                Ok(P2pHostIncoming::SendHandshakeReply(ready_bytes))
            }
            Self::AwaitingConfirm { mut session } => {
                let confirm_str = match std::str::from_utf8(data) {
                    Ok(s) => s,
                    Err(_) => {
                        *self = Self::AwaitingConfirm { session };
                        bail!("invalid utf-8 p2p e2ee_confirm");
                    }
                };
                let confirmed_ct = match session.verify_confirm_text(confirm_str) {
                    Ok(ct) => ct,
                    Err(err) => {
                        *self = Self::AwaitingConfirm { session };
                        bail!("p2p e2ee_confirm rejected: {err}");
                    }
                };
                *self = Self::Ready { session };
                Ok(P2pHostIncoming::Confirmed {
                    reply: confirmed_ct.into_bytes(),
                })
            }
            Self::Ready { mut session } => {
                let res = session.open_binary(data);
                let exceeded = session.exceeded_decrypt_failures();
                *self = Self::Ready { session };
                match res {
                    Ok(pt) => Ok(P2pHostIncoming::Plaintext(pt)),
                    Err(err) => {
                        if exceeded {
                            bail!("p2p e2ee decrypt failures exceeded: {err}");
                        }
                        Ok(P2pHostIncoming::DecryptWarning)
                    }
                }
            }
        }
    }

    fn seal_outbound(&mut self, plaintext: &[u8]) -> Result<Vec<u8>> {
        if plaintext.len().saturating_add(P2P_E2EE_FRAME_OVERHEAD) > MAX_P2P_FRAME_BYTES {
            bail!("p2p plaintext exceeds maximum encrypted frame size");
        }
        match self {
            Self::Ready { session } => session.seal_binary(plaintext),
            _ => bail!("p2p e2ee session not ready"),
        }
    }
}

struct PeerState {
    remote_set: bool,
    pending_candidates: Vec<RTCIceCandidateInit>,
    channel: Option<Arc<RTCDataChannel>>,
    closed: bool,
}

async fn send_framed_raw(channel: &RTCDataChannel, raw: &[u8]) -> Result<()> {
    let chunks = encode_framed_chunks(raw)?;
    for chunk in chunks {
        channel.send(&chunk).await?;
    }
    Ok(())
}

/// Answerer-side WebRTC peer connection for AdeckDaemon remote sessions.
/// Enforces Adeck E2EE v2 (`context.transport = "p2p"`) over the ordered DataChannel.
pub struct RemoteWebRtcPeer {
    pc: Arc<RTCPeerConnection>,
    state: Arc<Mutex<PeerState>>,
    e2ee: Arc<Mutex<P2pHostE2eeState>>,
    send_lock: Arc<Mutex<()>>,
    closed_flag: Arc<AtomicBool>,
}

impl RemoteWebRtcPeer {
    pub async fn new_answerer(
        ice_servers: Vec<String>,
        device_id: String,
        connection_id: String,
        host_keypair: Arc<E2eeKeypair>,
        event_tx: mpsc::Sender<PeerEvent>,
    ) -> Result<Self> {
        let api = shared_webrtc_api();
        let config = RTCConfiguration {
            ice_servers: if ice_servers.is_empty() {
                Vec::new()
            } else {
                vec![RTCIceServer {
                    urls: ice_servers,
                    ..Default::default()
                }]
            },
            ..Default::default()
        };
        let pc = Arc::new(
            api.new_peer_connection(config)
                .await
                .context("failed to create RTCPeerConnection")?,
        );
        let state = Arc::new(Mutex::new(PeerState {
            remote_set: false,
            pending_candidates: Vec::new(),
            channel: None,
            closed: false,
        }));
        let e2ee = Arc::new(Mutex::new(P2pHostE2eeState::new(
            device_id,
            connection_id,
            host_keypair,
        )));
        let send_lock = Arc::new(Mutex::new(()));
        let closed_flag = Arc::new(AtomicBool::new(false));

        // Emit local ICE candidates to signaling peer.
        let sig_tx = event_tx.clone();
        let sig_state = Arc::clone(&state);
        pc.on_ice_candidate(Box::new(move |cand: Option<RTCIceCandidate>| {
            let sig_tx = sig_tx.clone();
            let sig_state = Arc::clone(&sig_state);
            Box::pin(async move {
                let Some(cand) = cand else { return };
                if sig_state.lock().await.closed {
                    return;
                }
                if let Ok(init) = cand.to_json() {
                    let mut signal = json!({
                        "kind": "candidate",
                        "candidate": init.candidate,
                        "line": init.sdp_mline_index.unwrap_or(0),
                    });
                    if let Some(mid) = init.sdp_mid {
                        signal["mid"] = Value::String(mid);
                    }
                    let _ = sig_tx.try_send(PeerEvent::Signal(signal));
                }
            })
        }));

        // Monitor ICE connection failures.
        let ice_tx = event_tx.clone();
        let ice_state = Arc::clone(&state);
        pc.on_ice_connection_state_change(Box::new(move |ice: RTCIceConnectionState| {
            let ice_tx = ice_tx.clone();
            let ice_state = Arc::clone(&ice_state);
            Box::pin(async move {
                if ice_state.lock().await.closed {
                    return;
                }
                if matches!(
                    ice,
                    RTCIceConnectionState::Failed | RTCIceConnectionState::Closed
                ) {
                    let _ = ice_tx.try_send(PeerEvent::Failure(format!("ice_{ice:?}")));
                }
            })
        }));

        // Accept the initiator's ordered DataChannel (`adeck-terminal-v1`, `adeck-device-v1`, etc.).
        let dc_tx = event_tx.clone();
        let dc_state = Arc::clone(&state);
        let dc_e2ee = Arc::clone(&e2ee);
        let dc_send_lock = Arc::clone(&send_lock);
        pc.on_data_channel(Box::new(move |dc: Arc<RTCDataChannel>| {
            let dc_tx = dc_tx.clone();
            let dc_state = Arc::clone(&dc_state);
            let dc_e2ee = Arc::clone(&dc_e2ee);
            let dc_send_lock = Arc::clone(&dc_send_lock);
            Box::pin(async move {
                let label = dc.label().to_string();
                {
                    let mut guard = dc_state.lock().await;
                    if guard.closed {
                        let _ = dc.close().await;
                        return;
                    }
                    guard.channel = Some(Arc::clone(&dc));
                }
                debug!(label = %label, "accepted WebRTC data channel; awaiting E2EE v2 handshake");

                let open_tx = dc_tx.clone();
                let open_state = Arc::clone(&dc_state);
                let open_e2ee = Arc::clone(&dc_e2ee);
                // Capture Weak<RTCDataChannel> to avoid an `RTCDataChannel -> on_open -> RTCDataChannel`
                // strong reference cycle that leaks SCTP/ICE transport resources after close.
                let open_dc = Arc::downgrade(&dc);
                dc.on_open(Box::new(move || {
                    let open_tx = open_tx.clone();
                    let open_state = Arc::clone(&open_state);
                    let open_e2ee = Arc::clone(&open_e2ee);
                    let open_dc = open_dc.clone();
                    Box::pin(async move {
                        tokio::spawn(async move {
                            tokio::time::sleep(Duration::from_secs(P2P_E2EE_HANDSHAKE_TIMEOUT_SECS))
                                .await;
                            let closed = open_state.lock().await.closed;
                            let ready = open_e2ee.lock().await.is_ready();
                            if !closed && !ready {
                                open_state.lock().await.closed = true;
                                if let Some(dc) = open_dc.upgrade() {
                                    let _ = dc.close().await;
                                }
                                let _ = open_tx
                                    .try_send(PeerEvent::Failure("e2ee_handshake_timeout".into()));
                            }
                        });
                    })
                }));

                let close_tx = dc_tx.clone();
                let close_state = Arc::clone(&dc_state);
                dc.on_close(Box::new(move || {
                    let close_tx = close_tx.clone();
                    let close_state = Arc::clone(&close_state);
                    Box::pin(async move {
                        if !close_state.lock().await.closed {
                            let _ = close_tx.try_send(PeerEvent::Failure("channel_closed".into()));
                        }
                    })
                }));

                let msg_tx = dc_tx.clone();
                let msg_state = Arc::clone(&dc_state);
                let msg_e2ee = Arc::clone(&dc_e2ee);
                let msg_send_lock = Arc::clone(&dc_send_lock);
                let msg_dc = Arc::downgrade(&dc);
                let reassembler = Arc::new(Mutex::new(FrameReassembler::default()));
                dc.on_message(Box::new(move |msg: DataChannelMessage| {
                    let msg_tx = msg_tx.clone();
                    let msg_state = Arc::clone(&msg_state);
                    let msg_e2ee = Arc::clone(&msg_e2ee);
                    let msg_send_lock = Arc::clone(&msg_send_lock);
                    let msg_dc = msg_dc.clone();
                    let reassembler = Arc::clone(&reassembler);
                    Box::pin(async move {
                        if msg_state.lock().await.closed {
                            return;
                        }
                        let Some(dc) = msg_dc.upgrade() else {
                            return;
                        };
                        let complete = match reassembler.lock().await.push(&msg.data) {
                            Ok(Some(buf)) => buf,
                            Ok(None) => return,
                            Err(err) => {
                                msg_state.lock().await.closed = true;
                                let _ = dc.close().await;
                                let _ = msg_tx.try_send(PeerEvent::Failure(err.to_string()));
                                return;
                            }
                        };

                        let outcome = {
                            let mut guard = msg_e2ee.lock().await;
                            guard.handle_incoming(&complete)
                        };
                        match outcome {
                            Ok(P2pHostIncoming::SendHandshakeReply(reply)) => {
                                let _send_guard = msg_send_lock.lock().await;
                                if let Err(err) = send_framed_raw(&dc, &reply).await {
                                    msg_state.lock().await.closed = true;
                                    let _ = dc.close().await;
                                    let _ = msg_tx.try_send(PeerEvent::Failure(format!(
                                        "e2ee_ready_send_failed: {err}"
                                    )));
                                }
                            }
                            Ok(P2pHostIncoming::Confirmed { reply }) => {
                                let _send_guard = msg_send_lock.lock().await;
                                if let Err(err) = send_framed_raw(&dc, &reply).await {
                                    msg_state.lock().await.closed = true;
                                    let _ = dc.close().await;
                                    let _ = msg_tx.try_send(PeerEvent::Failure(format!(
                                        "e2ee_confirmed_send_failed: {err}"
                                    )));
                                    return;
                                }
                                let _ = msg_tx.try_send(PeerEvent::Open);
                            }
                            Ok(P2pHostIncoming::Plaintext(pt)) => {
                                if let Ok(val) = serde_json::from_slice::<Value>(&pt) {
                                    let _ = msg_tx.try_send(PeerEvent::Message(val));
                                } else {
                                    let _ = msg_tx.try_send(PeerEvent::Binary(pt));
                                }
                            }
                            Ok(P2pHostIncoming::DecryptWarning) => {}
                            Err(err) => {
                                msg_state.lock().await.closed = true;
                                let _ = dc.close().await;
                                let _ = msg_tx.try_send(PeerEvent::Failure(err.to_string()));
                            }
                        }
                    })
                }));
            })
        }));

        Ok(Self {
            pc,
            state,
            e2ee,
            send_lock,
            closed_flag,
        })
    }

    /// Apply a remote SDP offer/answer or ICE candidate signal packet.
    pub async fn handle_signal(
        &self,
        signal: &Value,
        event_tx: &mpsc::Sender<PeerEvent>,
    ) -> Result<()> {
        if self.state.lock().await.closed {
            return Ok(());
        }
        let kind = signal.get("kind").and_then(Value::as_str).unwrap_or("");
        match kind {
            "offer" => {
                let sdp = signal
                    .get("sdp")
                    .and_then(Value::as_str)
                    .context("missing offer sdp")?;
                let offer = RTCSessionDescription::offer(sdp.to_string())?;
                self.pc.set_remote_description(offer).await?;

                let pending = {
                    let mut guard = self.state.lock().await;
                    guard.remote_set = true;
                    std::mem::take(&mut guard.pending_candidates)
                };
                for cand in pending {
                    let _ = self.pc.add_ice_candidate(cand).await;
                }

                let answer = self.pc.create_answer(None).await?;
                self.pc.set_local_description(answer.clone()).await?;
                let _ = event_tx
                    .send(PeerEvent::Signal(json!({
                        "kind": "answer",
                        "sdp": answer.sdp,
                    })))
                    .await;
            }
            "candidate" => {
                let Some(candidate) = signal.get("candidate").and_then(Value::as_str) else {
                    return Ok(());
                };
                let line = signal
                    .get("line")
                    .and_then(Value::as_u64)
                    .and_then(|v| u16::try_from(v).ok());
                let mid = signal
                    .get("mid")
                    .and_then(Value::as_str)
                    .map(ToString::to_string);
                let init = RTCIceCandidateInit {
                    candidate: candidate.to_string(),
                    sdp_mid: mid,
                    sdp_mline_index: line,
                    ..Default::default()
                };
                let remote_set = self.state.lock().await.remote_set;
                if remote_set {
                    let _ = self.pc.add_ice_candidate(init).await;
                } else {
                    let mut guard = self.state.lock().await;
                    if guard.pending_candidates.len() < MAX_QUEUED_CANDIDATES {
                        guard.pending_candidates.push(init);
                    }
                }
            }
            _ => {}
        }
        Ok(())
    }

    pub async fn send_json(&self, value: &Value) -> Result<()> {
        let bytes = serde_json::to_vec(value)?;
        self.send_binary(&bytes).await
    }

    pub async fn send_binary(&self, bytes: &[u8]) -> Result<()> {
        if bytes.len().saturating_add(P2P_E2EE_FRAME_OVERHEAD) > MAX_P2P_FRAME_BYTES {
            bail!("p2p payload too large for encrypted frame");
        }
        // Hold send_lock across seal + wire send so monotonic counters never reorder on the wire.
        let _send_guard = self.send_lock.lock().await;
        let channel = {
            let guard = self.state.lock().await;
            if guard.closed {
                bail!("peer closed");
            }
            guard.channel.clone().context("data channel not ready")?
        };
        let sealed = {
            let mut e2ee_guard = self.e2ee.lock().await;
            e2ee_guard.seal_outbound(bytes)?
        };
        if let Err(err) = send_framed_raw(&channel, &sealed).await {
            // Close immediately on wire failure so outbound_counter can never desync silently.
            self.state.lock().await.closed = true;
            let _ = channel.close().await;
            return Err(err);
        }
        Ok(())
    }

    pub async fn close(&self) {
        self.closed_flag.store(true, Ordering::SeqCst);
        let channel = {
            let mut guard = self.state.lock().await;
            guard.closed = true;
            guard.pending_candidates.clear();
            guard.channel.take()
        };
        if let Some(dc) = channel {
            dc.on_open(Box::new(|| Box::pin(async {})));
            dc.on_close(Box::new(|| Box::pin(async {})));
            dc.on_message(Box::new(|_| Box::pin(async {})));
            let _ = dc.close().await;
        }
        self.pc.on_ice_candidate(Box::new(|_| Box::pin(async {})));
        self.pc
            .on_ice_connection_state_change(Box::new(|_| Box::pin(async {})));
        self.pc.on_data_channel(Box::new(|_| Box::pin(async {})));
        let _ = self.pc.close().await;
    }
}

impl Drop for RemoteWebRtcPeer {
    fn drop(&mut self) {
        if self.closed_flag.swap(true, Ordering::SeqCst) {
            return;
        }
        // Ensure ICE UDP sockets are released even if the owning session task was aborted
        // before calling `close().await`.
        let pc = Arc::clone(&self.pc);
        let state = Arc::clone(&self.state);
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn(async move {
                let channel = {
                    let mut guard = state.lock().await;
                    guard.closed = true;
                    guard.pending_candidates.clear();
                    guard.channel.take()
                };
                if let Some(dc) = channel {
                    dc.on_open(Box::new(|| Box::pin(async {})));
                    dc.on_close(Box::new(|| Box::pin(async {})));
                    dc.on_message(Box::new(|_| Box::pin(async {})));
                    let _ = dc.close().await;
                }
                pc.on_ice_candidate(Box::new(|_| Box::pin(async {})));
                pc.on_ice_connection_state_change(Box::new(|_| Box::pin(async {})));
                pc.on_data_channel(Box::new(|_| Box::pin(async {})));
                let _ = pc.close().await;
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use adeck_protocol::e2ee::{ClientE2eeV2Session, ClientReadyVerdict, E2eeV2Ready};

    #[test]
    fn framing_round_trip_matches_swift_wire_format() {
        let payload = vec![b'x'; 25_000];
        let chunks = encode_framed_chunks(&payload).unwrap();
        // 1 header + ceil(25_000 / 12_000) = 4 chunks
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
    fn framing_rejects_oversized_or_zero_payloads() {
        assert!(encode_framed_chunks(&[]).is_err());
        assert!(encode_framed_chunks(&vec![0u8; MAX_P2P_FRAME_BYTES + 1]).is_err());

        let mut reassembler = FrameReassembler::default();
        assert!(reassembler.push(&0u32.to_be_bytes()).is_err());
        assert!(
            reassembler
                .push(&((MAX_P2P_FRAME_BYTES as u32) + 1).to_be_bytes())
                .is_err()
        );
    }

    #[test]
    fn p2p_host_e2ee_state_machine_completes_handshake_and_encrypts_binary_frames() {
        let host_keys = Arc::new(E2eeKeypair::generate());
        let mut host = P2pHostE2eeState::new("dev-1".into(), "conn-1".into(), Arc::clone(&host_keys));
        assert!(!host.is_ready());
        assert!(host.seal_outbound(b"too-early").is_err());

        let ctx = E2eeV2Context::p2p("dev-1", "conn-1");
        let mut client = ClientE2eeV2Session::initiate(&host_keys.public_key_b64(), ctx).unwrap();

        let hello_bytes = serde_json::to_vec(&client.hello).unwrap();
        let ready_bytes = match host.handle_incoming(&hello_bytes).unwrap() {
            P2pHostIncoming::SendHandshakeReply(b) => b,
            other => panic!("expected SendHandshakeReply, got {other:?}"),
        };
        let ready: E2eeV2Ready = serde_json::from_slice(&ready_bytes).unwrap();
        assert_eq!(client.accept_ready(&ready), ClientReadyVerdict::Accepted);

        let confirm_ct = client.seal_confirm_text().unwrap();
        let confirmed_bytes = match host.handle_incoming(confirm_ct.as_bytes()).unwrap() {
            P2pHostIncoming::Confirmed { reply } => reply,
            other => panic!("expected Confirmed, got {other:?}"),
        };
        assert!(host.is_ready());
        client
            .verify_confirmed_text(std::str::from_utf8(&confirmed_bytes).unwrap())
            .unwrap();

        // Client -> Host encrypted binary frame (carrying JSON).
        let req = br#"{"type":"sync"}"#;
        let sealed_req = client.seal_binary(req).unwrap();
        assert_eq!(sealed_req.len(), req.len() + P2P_E2EE_FRAME_OVERHEAD);
        match host.handle_incoming(&sealed_req).unwrap() {
            P2pHostIncoming::Plaintext(pt) => assert_eq!(pt, req),
            other => panic!("expected Plaintext, got {other:?}"),
        }

        // Host -> Client encrypted binary frame.
        let resp = br#"{"type":"snapshot","seq":1}"#;
        let sealed_resp = host.seal_outbound(resp).unwrap();
        assert_eq!(sealed_resp.len(), resp.len() + P2P_E2EE_FRAME_OVERHEAD);
        assert_eq!(client.open_binary(&sealed_resp).unwrap(), resp);

        // Oversized plaintext must fail BEFORE advancing outbound_counter.
        let oversized = vec![b'a'; MAX_P2P_FRAME_BYTES - P2P_E2EE_FRAME_OVERHEAD + 1];
        assert!(host.seal_outbound(&oversized).is_err());
        let next_resp = br#"{"type":"delta","seq":2}"#;
        let sealed_next = host.seal_outbound(next_resp).unwrap();
        assert_eq!(client.open_binary(&sealed_next).unwrap(), next_resp);
    }

    #[test]
    fn p2p_host_e2ee_rejects_unencrypted_legacy_client_and_wrong_transport_context() {
        let host_keys = Arc::new(E2eeKeypair::generate());
        let mut host = P2pHostE2eeState::new("dev-1".into(), "conn-1".into(), Arc::clone(&host_keys));

        // Legacy unencrypted client sends {"type":"sync"} immediately on open.
        assert!(host.handle_incoming(br#"{"type":"sync"}"#).is_err());
        assert!(!host.is_ready());

        // Relay-context hello must not be accepted on P2P transport (domain separation).
        let relay_ctx = E2eeV2Context::relay("dev-1", "conn-1");
        let relay_client =
            ClientE2eeV2Session::initiate(&host_keys.public_key_b64(), relay_ctx).unwrap();
        let hello_bytes = serde_json::to_vec(&relay_client.hello).unwrap();
        assert!(host.handle_incoming(&hello_bytes).is_err());
    }

    #[tokio::test]
    async fn webrtc_peer_closes_cleanly_on_close_and_drop_without_leaking_state() {
        let host_keys = Arc::new(E2eeKeypair::generate());
        let (tx, _rx) = mpsc::channel(8);
        let peer = RemoteWebRtcPeer::new_answerer(
            Vec::new(),
            "dev-1".to_string(),
            "conn-close".to_string(),
            Arc::clone(&host_keys),
            tx,
        )
        .await
        .expect("answerer should construct");

        let pc_weak = Arc::downgrade(&peer.pc);
        peer.close().await;
        assert_eq!(
            peer.pc.connection_state(),
            webrtc::peer_connection::peer_connection_state::RTCPeerConnectionState::Closed
        );
        drop(peer);
        // Allow detached WebRTC cleanup tasks a brief tick to settle.
        tokio::time::sleep(Duration::from_millis(40)).await;
        assert!(
            pc_weak.upgrade().is_none()
                || pc_weak.upgrade().is_some_and(|pc| {
                    pc.connection_state()
                        == webrtc::peer_connection::peer_connection_state::RTCPeerConnectionState::Closed
                })
        );

        // Dropping an unclosed peer must still close the underlying RTCPeerConnection via Drop.
        let (tx2, _rx2) = mpsc::channel(8);
        let unclosed = RemoteWebRtcPeer::new_answerer(
            Vec::new(),
            "dev-1".to_string(),
            "conn-drop".to_string(),
            host_keys,
            tx2,
        )
        .await
        .expect("second answerer should construct");
        let pc_ref = Arc::clone(&unclosed.pc);
        drop(unclosed);
        tokio::time::sleep(Duration::from_millis(80)).await;
        assert_eq!(
            pc_ref.connection_state(),
            webrtc::peer_connection::peer_connection_state::RTCPeerConnectionState::Closed
        );
    }
}
