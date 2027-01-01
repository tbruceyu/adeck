//! Cross-platform client-side remote access policy & pure state machines:
//! - TOFU host key pinning evaluation
//! - Client-side P2P E2EE v2 DataChannel codec (`context.transport = "p2p"`)
//! - Splice WebSocket close-code mapping & capability checks
//! - Control-socket heartbeat watchdog evaluation

use anyhow::{Result, anyhow, bail};
use serde::{Deserialize, Serialize};

use crate::e2ee::{
    ClientE2eeV2Session, ClientReadyVerdict, E2eeKeypair, E2eeV2Context, E2eeV2Ready,
    decode_public_key_b64, public_key_short_fingerprint,
};
use crate::{
    SPLICE_CLOSE_BAD_CREDENTIAL, SPLICE_CLOSE_HOST_OFFLINE, SPLICE_CLOSE_LIMIT_EXCEEDED,
    SPLICE_CLOSE_PEER_DROPPED,
};

pub const P2P_E2EE_FRAME_OVERHEAD_BYTES: usize = 28; // 12B IV + 16B GCM tag

// ---------------------------------------------------------------------------
// TOFU Host Key Evaluation
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum TofuPinDecision {
    Matched {
        public_key_b64: String,
    },
    TofuPending {
        public_key_b64: String,
    },
    Mismatch {
        pinned_fingerprint: String,
        received_fingerprint: String,
        received_public_key_b64: String,
    },
}

/// Evaluates an advertised host X25519 public key against an optional previously
/// pinned key for `(server_origin, device_id)`.
pub fn evaluate_tofu_pin(
    pinned_key_b64: Option<&str>,
    advertised_key_b64: &str,
) -> Result<TofuPinDecision> {
    let advertised_raw = decode_public_key_b64(advertised_key_b64)?;
    if let Some(pinned) = pinned_key_b64 {
        if pinned == advertised_key_b64 {
            return Ok(TofuPinDecision::Matched {
                public_key_b64: pinned.to_string(),
            });
        }
        let pinned_fp = decode_public_key_b64(pinned)
            .map(|raw| public_key_short_fingerprint(&raw))
            .unwrap_or_else(|_| "unknown".to_string());
        let received_fp = public_key_short_fingerprint(&advertised_raw);
        return Ok(TofuPinDecision::Mismatch {
            pinned_fingerprint: pinned_fp,
            received_fingerprint: received_fp,
            received_public_key_b64: advertised_key_b64.to_string(),
        });
    }
    Ok(TofuPinDecision::TofuPending {
        public_key_b64: advertised_key_b64.to_string(),
    })
}

// ---------------------------------------------------------------------------
// Splice Close Code & Capability Helpers
// ---------------------------------------------------------------------------

pub fn map_splice_close_code(close_code: u16) -> &'static str {
    match close_code {
        SPLICE_CLOSE_BAD_CREDENTIAL => "session_revoked",
        SPLICE_CLOSE_HOST_OFFLINE => "device_offline",
        SPLICE_CLOSE_PEER_DROPPED => "disconnected",
        SPLICE_CLOSE_LIMIT_EXCEEDED => "server_busy",
        _ => "network",
    }
}

/// Returns `true` only when the server explicitly provided `host_capabilities`
/// and `"e2ee_p2p_v2"` is absent. Missing `host_capabilities` returns `false`
/// for backward compatibility with older gateways.
pub fn host_lacks_p2p_e2ee_capability(capabilities: Option<&[String]>) -> bool {
    let Some(caps) = capabilities else {
        return false;
    };
    !caps.iter().any(|c| c == "e2ee_p2p_v2")
}

// ---------------------------------------------------------------------------
// Control-Socket Heartbeat Watchdog
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum HeartbeatDecision {
    Healthy = 0,
    ProbeNow = 1,
    StaleClose = 2,
}

/// Pure watchdog evaluating whether the control WebSocket should send a normal
/// ping (`Healthy`), trigger an active probe after OS suspension / wall-clock
/// jump (`ProbeNow`), or close as stale (`StaleClose`).
#[allow(clippy::too_many_arguments)]
pub fn evaluate_socket_heartbeat(
    now_sec: f64,
    opened_at_sec: f64,
    last_pong_sec: f64,
    last_activity_sec: f64,
    last_tick_sec: f64,
    probe_grace_until_sec: f64,
    has_pong: bool,
    tick_index: i64,
) -> HeartbeatDecision {
    if now_sec < probe_grace_until_sec {
        return HeartbeatDecision::Healthy;
    }
    // A 5-second sleep taking >10s of wall clock indicates the OS suspended or
    // throttled the process; probe actively rather than killing a live socket.
    if tick_index >= 1 && (now_sec - last_tick_sec) > 10.0 {
        return HeartbeatDecision::ProbeNow;
    }
    if tick_index < 2 {
        return HeartbeatDecision::Healthy;
    }
    if !has_pong && last_activity_sec <= opened_at_sec {
        // Allow 10s for cold 5G TLS + WebSocket handshake before declaring dead.
        return if (now_sec - opened_at_sec) > 10.0 {
            HeartbeatDecision::StaleClose
        } else {
            HeartbeatDecision::Healthy
        };
    }
    let last_seen = if has_pong {
        last_pong_sec.max(last_activity_sec)
    } else {
        last_activity_sec
    };
    // Tolerate transient 5G RTT jitter (18s watchdog on 5s ping cadence).
    if (now_sec - last_seen) > 18.0 {
        HeartbeatDecision::StaleClose
    } else {
        HeartbeatDecision::Healthy
    }
}

// ---------------------------------------------------------------------------
// Client-Side E2EE v2 P2P DataChannel Codec (`context.transport = "p2p"`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum P2pClientIncoming {
    SendConfirm(Vec<u8>),
    Confirmed,
    Plaintext(Vec<u8>),
    HostKeyMismatch {
        pinned_fingerprint: String,
        received_fingerprint: String,
        received_public_key_b64: String,
    },
    DecryptWarning,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum P2pClientState {
    AwaitingReady,
    AwaitingConfirmed,
    Ready,
}

/// Pure client-side state machine enforcing `adeck-e2ee/v2` (`transport = "p2p"`)
/// inside an ordered WebRTC DataChannel.
pub struct P2pClientE2eeCodec {
    hello_json_bytes: Vec<u8>,
    session: ClientE2eeV2Session,
    state: P2pClientState,
}

impl P2pClientE2eeCodec {
    pub fn new(
        expected_host_public_key_b64: &str,
        device_id: String,
        connection_id: String,
    ) -> Result<Self> {
        let context = E2eeV2Context::p2p(device_id, connection_id);
        let session = ClientE2eeV2Session::initiate(expected_host_public_key_b64, context)?;
        let hello_json_bytes = serde_json::to_vec(&session.hello)?;
        Ok(Self {
            hello_json_bytes,
            session,
            state: P2pClientState::AwaitingReady,
        })
    }

    pub fn new_deterministic(
        expected_host_public_key_b64: &str,
        device_id: String,
        connection_id: String,
        client_ephemeral: E2eeKeypair,
        client_nonce: [u8; 32],
    ) -> Result<Self> {
        let context = E2eeV2Context::p2p(device_id, connection_id);
        let session = ClientE2eeV2Session::initiate_deterministic(
            expected_host_public_key_b64,
            context,
            client_ephemeral,
            client_nonce,
        )?;
        let hello_json_bytes = serde_json::to_vec(&session.hello)?;
        Ok(Self {
            hello_json_bytes,
            session,
            state: P2pClientState::AwaitingReady,
        })
    }

    pub fn hello_json_bytes(&self) -> &[u8] {
        &self.hello_json_bytes
    }

    pub fn is_ready(&self) -> bool {
        self.state == P2pClientState::Ready
    }

    pub fn handle_incoming(&mut self, data: &[u8]) -> Result<P2pClientIncoming> {
        match self.state {
            P2pClientState::AwaitingReady => {
                let ready: E2eeV2Ready = serde_json::from_slice(data)
                    .map_err(|_| anyhow!("invalid e2ee_ready JSON"))?;
                match self.session.accept_ready(&ready) {
                    ClientReadyVerdict::Accepted => {
                        let confirm_ct = self.session.seal_confirm_text()?;
                        self.state = P2pClientState::AwaitingConfirmed;
                        Ok(P2pClientIncoming::SendConfirm(confirm_ct.into_bytes()))
                    }
                    ClientReadyVerdict::HostKeyMismatch => {
                        let pinned_fp =
                            public_key_short_fingerprint(self.session.pinned_host_public_key());
                        let received_fp = decode_public_key_b64(&ready.host_public_key_b64)
                            .map(|raw| public_key_short_fingerprint(&raw))
                            .unwrap_or_else(|_| "unknown".to_string());
                        Ok(P2pClientIncoming::HostKeyMismatch {
                            pinned_fingerprint: pinned_fp,
                            received_fingerprint: received_fp,
                            received_public_key_b64: ready.host_public_key_b64,
                        })
                    }
                    ClientReadyVerdict::Unexpected => bail!("invalid e2ee_ready handshake"),
                }
            }
            P2pClientState::AwaitingConfirmed => {
                let confirmed_ct = std::str::from_utf8(data)
                    .map_err(|_| anyhow!("e2ee_confirmed payload is not UTF-8"))?;
                self.session.verify_confirmed_text(confirmed_ct)?;
                self.state = P2pClientState::Ready;
                Ok(P2pClientIncoming::Confirmed)
            }
            P2pClientState::Ready => match self.session.open_binary(data) {
                Ok(pt) => Ok(P2pClientIncoming::Plaintext(pt)),
                Err(err) => {
                    if self.session.exceeded_decrypt_failures() {
                        Err(err)
                    } else {
                        Ok(P2pClientIncoming::DecryptWarning)
                    }
                }
            },
        }
    }

    pub fn seal_outbound(&mut self, plaintext: &[u8], max_wire_bytes: usize) -> Result<Vec<u8>> {
        if plaintext.len().saturating_add(P2P_E2EE_FRAME_OVERHEAD_BYTES) > max_wire_bytes {
            bail!("outbound payload exceeds max wire bytes");
        }
        if self.state != P2pClientState::Ready {
            bail!("P2P E2EE session not ready");
        }
        self.session.seal_binary(plaintext)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::e2ee::{E2eeV2Hello, HostE2eeV2Session};

    #[test]
    fn tofu_pin_evaluation_matches_pending_and_mismatch() {
        let k1 = E2eeKeypair::from_secret_bytes([0x11; 32]);
        let k2 = E2eeKeypair::from_secret_bytes([0x22; 32]);

        let pending = evaluate_tofu_pin(None, &k1.public_key_b64()).unwrap();
        assert_eq!(
            pending,
            TofuPinDecision::TofuPending {
                public_key_b64: k1.public_key_b64()
            }
        );

        let matched =
            evaluate_tofu_pin(Some(&k1.public_key_b64()), &k1.public_key_b64()).unwrap();
        assert_eq!(
            matched,
            TofuPinDecision::Matched {
                public_key_b64: k1.public_key_b64()
            }
        );

        let mismatch =
            evaluate_tofu_pin(Some(&k1.public_key_b64()), &k2.public_key_b64()).unwrap();
        assert_eq!(
            mismatch,
            TofuPinDecision::Mismatch {
                pinned_fingerprint: k1.short_fingerprint(),
                received_fingerprint: k2.short_fingerprint(),
                received_public_key_b64: k2.public_key_b64(),
            }
        );
    }

    #[test]
    fn p2p_client_codec_full_handshake_and_binary_round_trip() {
        let host_static = E2eeKeypair::from_secret_bytes([0x41; 32]);
        let mut client = P2pClientE2eeCodec::new(
            &host_static.public_key_b64(),
            "dev-1".into(),
            "conn-1".into(),
        )
        .unwrap();
        assert!(!client.is_ready());

        let hello: E2eeV2Hello = serde_json::from_slice(client.hello_json_bytes()).unwrap();
        let expected_ctx = E2eeV2Context::p2p("dev-1", "conn-1");
        let mut host = HostE2eeV2Session::accept_hello(&hello, &host_static, &expected_ctx).unwrap();

        let ready_bytes = serde_json::to_vec(&host.ready).unwrap();
        let confirm = match client.handle_incoming(&ready_bytes).unwrap() {
            P2pClientIncoming::SendConfirm(bytes) => bytes,
            other => panic!("expected SendConfirm, got {other:?}"),
        };
        let confirmed_ct = host
            .verify_confirm_text(std::str::from_utf8(&confirm).unwrap())
            .unwrap();
        assert_eq!(
            client.handle_incoming(confirmed_ct.as_bytes()).unwrap(),
            P2pClientIncoming::Confirmed
        );
        assert!(client.is_ready());

        // Client -> Host binary frame
        let msg = b"{\"type\":\"ping\"}";
        let sealed = client.seal_outbound(msg, crate::MAX_P2P_FRAME_BYTES).unwrap();
        assert_eq!(sealed.len(), msg.len() + P2P_E2EE_FRAME_OVERHEAD_BYTES);
        assert_eq!(host.open_binary(&sealed).unwrap(), msg);

        // Host -> Client binary frame
        let reply = b"{\"type\":\"pong\"}";
        let host_sealed = host.seal_binary(reply).unwrap();
        assert_eq!(
            client.handle_incoming(&host_sealed).unwrap(),
            P2pClientIncoming::Plaintext(reply.to_vec())
        );
    }

    #[test]
    fn heartbeat_watchdog_handles_suspension_and_stale_windows() {
        // Wall-clock jump > 10s on tick >= 1 triggers ProbeNow
        assert_eq!(
            evaluate_socket_heartbeat(120.0, 100.0, 105.0, 105.0, 105.0, 0.0, true, 1),
            HeartbeatDecision::ProbeNow
        );
        // Inside probe grace window stays Healthy
        assert_eq!(
            evaluate_socket_heartbeat(120.0, 100.0, 105.0, 105.0, 105.0, 125.0, true, 3),
            HeartbeatDecision::Healthy
        );
        // Initial handshake timeout > 10s with no pong and no activity triggers StaleClose
        assert_eq!(
            evaluate_socket_heartbeat(111.0, 100.0, 0.0, 100.0, 106.0, 0.0, false, 2),
            HeartbeatDecision::StaleClose
        );
        // >18s since last seen triggers StaleClose
        assert_eq!(
            evaluate_socket_heartbeat(130.0, 100.0, 110.0, 111.0, 125.0, 0.0, true, 5),
            HeartbeatDecision::StaleClose
        );
        // Within 18s stays Healthy
        assert_eq!(
            evaluate_socket_heartbeat(128.0, 100.0, 110.0, 111.0, 123.0, 0.0, true, 5),
            HeartbeatDecision::Healthy
        );
    }

    #[test]
    fn splice_close_code_mapping_and_capability_check() {
        assert_eq!(map_splice_close_code(4401), "session_revoked");
        assert_eq!(map_splice_close_code(4404), "device_offline");
        assert_eq!(map_splice_close_code(4408), "disconnected");
        assert_eq!(map_splice_close_code(4429), "server_busy");
        assert_eq!(map_splice_close_code(1006), "network");

        assert!(!host_lacks_p2p_e2ee_capability(None));
        assert!(host_lacks_p2p_e2ee_capability(Some(&["e2ee_splice_v2".into()])));
        assert!(!host_lacks_p2p_e2ee_capability(Some(&[
            "e2ee_splice_v2".into(),
            "e2ee_p2p_v2".into()
        ])));
    }
}
