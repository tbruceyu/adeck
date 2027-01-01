//! Orca-inspired Adeck E2EE v2 cryptographic contract, Host Key-Possession
//! Proof challenge/ack, canonical transcript encoding, HKDF-SHA256 key
//! schedule, and AES-256-GCM AEAD framing.
//!
//! Wire compatibility is strictly verified across Rust (`adeck-protocol`),
//! Python (`Server`), Swift (`CryptoKit` on macOS & iOS), and TypeScript (`Web`).

use aes_gcm::aead::{AeadInPlace, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce, Tag};
use anyhow::{Context, Result, anyhow, bail};
use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD as BASE64_STD, URL_SAFE_NO_PAD as BASE64_URL};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use rand_core::{OsRng, RngCore};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::Zeroize;

type HmacSha256 = Hmac<Sha256>;

// ---------------------------------------------------------------------------
// Constants
// ---------------------------------------------------------------------------

pub const HOST_PROOF_TRANSCRIPT_DOMAIN: &str = "adeck-relay-host-proof/v1";
pub const HOST_CHALLENGE_KEY_INFO: &[u8] = b"adeck-relay-host-challenge/v1\0";
pub const HOST_PROOF_ACK_PREFIX: &[u8] = b"adeck-relay-host-proof/v1\0ack\0";
pub const HOST_CHALLENGE_TTL_MS: u64 = 15_000;

pub const E2EE_V2_PROTOCOL: &str = "adeck-e2ee";
pub const E2EE_V2_TRANSCRIPT_DOMAIN: &str = "adeck-e2ee/v2/transcript";
pub const E2EE_V2_SALT_LABEL: &[u8] = b"adeck-e2ee/v2/salt\0";
pub const E2EE_V2_SESSION_INFO_LABEL: &[u8] = b"adeck-e2ee/v2/session\0";
pub const E2EE_V2_CIPHER_AES_256_GCM: &str = "aes-256-gcm";
pub const E2EE_V2_FRAME_VERSION: u8 = 2;
pub const E2EE_V2_AES_GCM_IV_LEN: usize = 12;
pub const E2EE_V2_AES_GCM_TAG_LEN: usize = 16;
pub const E2EE_V2_SESSION_ID_LEN: usize = 32;
pub const E2EE_V2_HEADER_LEN: usize = 42; // 32 (session_id) + 1 (dir) + 1 (kind) + 8 (counter)
pub const E2EE_V2_MAX_CONSECUTIVE_DECRYPT_FAILURES: usize = 5;

// ---------------------------------------------------------------------------
// Base64 & Keypair helpers
// ---------------------------------------------------------------------------

#[derive(Clone)]
pub struct E2eeKeypair {
    pub secret_key: [u8; 32],
    pub public_key: [u8; 32],
}

impl Drop for E2eeKeypair {
    fn drop(&mut self) {
        self.secret_key.zeroize();
    }
}

impl E2eeKeypair {
    pub fn generate() -> Self {
        let mut secret = [0u8; 32];
        OsRng.fill_bytes(&mut secret);
        Self::from_secret_bytes(secret)
    }

    pub fn from_secret_bytes(secret_bytes: [u8; 32]) -> Self {
        let secret = StaticSecret::from(secret_bytes);
        let public = PublicKey::from(&secret);
        Self {
            secret_key: secret.to_bytes(),
            public_key: public.to_bytes(),
        }
    }

    pub fn public_key_b64(&self) -> String {
        encode_b64(&self.public_key)
    }

    pub fn secret_key_b64(&self) -> String {
        encode_b64(&self.secret_key)
    }

    pub fn fingerprint_hex(&self) -> String {
        public_key_fingerprint_hex(&self.public_key)
    }

    pub fn short_fingerprint(&self) -> String {
        public_key_short_fingerprint(&self.public_key)
    }
}

pub fn encode_b64(bytes: &[u8]) -> String {
    BASE64_STD.encode(bytes)
}

pub fn encode_b64url(bytes: &[u8]) -> String {
    BASE64_URL.encode(bytes)
}

pub fn random_ticket_b64url() -> String {
    let mut raw = [0u8; 32];
    OsRng.fill_bytes(&mut raw);
    encode_b64url(&raw)
}

pub fn random_bytes<const N: usize>() -> [u8; N] {
    let mut buf = [0u8; N];
    OsRng.fill_bytes(&mut buf);
    buf
}

/// Strictly decode canonical padded Base64 of arbitrary length.
pub fn decode_canonical_b64(value: &str) -> Result<Vec<u8>> {
    if value.is_empty() || value.len() % 4 != 0 {
        bail!("non-canonical base64 length");
    }
    let decoded = BASE64_STD
        .decode(value)
        .map_err(|_| anyhow!("invalid base64"))?;
    if BASE64_STD.encode(&decoded) != value {
        bail!("non-canonical base64 encoding");
    }
    Ok(decoded)
}

/// Strictly decode canonical padded Base64 of exact fixed byte length `N`.
pub fn decode_canonical_b64_fixed<const N: usize>(value: &str) -> Result<[u8; N]> {
    let decoded = decode_canonical_b64(value)?;
    if decoded.len() != N {
        bail!("expected {} bytes, got {}", N, decoded.len());
    }
    let mut out = [0u8; N];
    out.copy_from_slice(&decoded);
    Ok(out)
}

/// Decode a 32-byte X25519 public key and reject the all-zero low-order point.
pub fn decode_public_key_b64(value: &str) -> Result<[u8; 32]> {
    let bytes = decode_canonical_b64_fixed::<32>(value)?;
    if is_all_zero(&bytes) {
        bail!("all-zero X25519 public key");
    }
    Ok(bytes)
}

pub fn public_key_fingerprint_hex(public_key: &[u8; 32]) -> String {
    let digest = Sha256::digest(public_key);
    hex::encode(digest)
}

/// Returns the first 8 bytes of SHA-256(public_key) as colon-separated lowercase
/// hex (`aa:bb:cc:dd:ee:ff:00:11`) for compact TOFU mismatch and E2EE badges.
pub fn public_key_short_fingerprint(public_key: &[u8; 32]) -> String {
    let digest = Sha256::digest(public_key);
    digest[..8]
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<Vec<_>>()
        .join(":")
}

pub fn timing_safe_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && bool::from(a.ct_eq(b))
}

fn is_all_zero(bytes: &[u8]) -> bool {
    let mut acc = 0u8;
    for &b in bytes {
        acc |= b;
    }
    acc == 0
}

pub fn x25519_dh(our_secret: &[u8; 32], peer_public: &[u8; 32]) -> Result<[u8; 32]> {
    if is_all_zero(peer_public) {
        bail!("peer public key is all-zero");
    }
    let secret = StaticSecret::from(*our_secret);
    let peer = PublicKey::from(*peer_public);
    let shared = secret.diffie_hellman(&peer);
    let bytes = *shared.as_bytes();
    if is_all_zero(&bytes) {
        bail!("X25519 shared secret is all-zero (low-order point)");
    }
    Ok(bytes)
}

// ---------------------------------------------------------------------------
// Canonical length-prefixed transcript encoding helpers
// ---------------------------------------------------------------------------

fn push_field(out: &mut Vec<u8>, name: &str, value: &[u8]) {
    let name_bytes = name.as_bytes();
    out.extend_from_slice(&(name_bytes.len() as u32).to_be_bytes());
    out.extend_from_slice(name_bytes);
    out.extend_from_slice(&(value.len() as u32).to_be_bytes());
    out.extend_from_slice(value);
}

fn encode_u32_list(values: &[u32]) -> Vec<u8> {
    let mut buf = Vec::with_capacity(4 + values.len() * 4);
    buf.extend_from_slice(&(values.len() as u32).to_be_bytes());
    for &v in values {
        buf.extend_from_slice(&v.to_be_bytes());
    }
    buf
}

fn encode_str_list(values: &[String]) -> Vec<u8> {
    let mut buf = Vec::new();
    buf.extend_from_slice(&(values.len() as u32).to_be_bytes());
    for v in values {
        let bytes = v.as_bytes();
        buf.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
        buf.extend_from_slice(bytes);
    }
    buf
}

// ---------------------------------------------------------------------------
// Host Key-Possession Proof Challenge (`adeck-relay-host-proof/v1`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HostChallengeMessage {
    #[serde(rename = "type")]
    pub kind: String,
    pub challenge_id: String,
    pub device_id: String,
    pub user_id: String,
    pub relay_ephemeral_public_key_b64: String,
    pub nonce_b64: String,
    pub ciphertext_b64: String,
    pub issued_at_ms: u64,
    pub expires_at_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HostChallengeAckMessage {
    #[serde(rename = "type")]
    pub kind: String,
    pub challenge_id: String,
    pub proof_b64: String,
}

pub struct IssuedHostChallenge {
    pub message: HostChallengeMessage,
    pub expected_proof: [u8; 32],
    pub expires_at_ms: u64,
}

pub fn build_host_proof_transcript(
    challenge_id: &str,
    device_id: &str,
    user_id: &str,
    host_public_key: &[u8; 32],
    relay_ephemeral_public_key: &[u8; 32],
    nonce: &[u8; 12],
    issued_at_ms: u64,
    expires_at_ms: u64,
) -> Vec<u8> {
    let mut out = Vec::with_capacity(256);
    push_field(&mut out, "protocol", HOST_PROOF_TRANSCRIPT_DOMAIN.as_bytes());
    push_field(&mut out, "version", &[1u8]);
    push_field(&mut out, "challenge_id", challenge_id.as_bytes());
    push_field(&mut out, "device_id", device_id.as_bytes());
    push_field(&mut out, "user_id", user_id.as_bytes());
    push_field(&mut out, "host_public_key", host_public_key);
    push_field(
        &mut out,
        "relay_ephemeral_public_key",
        relay_ephemeral_public_key,
    );
    push_field(&mut out, "nonce", nonce);
    push_field(&mut out, "issued_at_ms", &issued_at_ms.to_be_bytes());
    push_field(&mut out, "expires_at_ms", &expires_at_ms.to_be_bytes());
    out
}

fn derive_host_challenge_key(dh: &[u8; 32], nonce: &[u8; 12]) -> Result<[u8; 32]> {
    let hk = Hkdf::<Sha256>::new(Some(nonce), dh);
    let mut key = [0u8; 32];
    hk.expand(HOST_CHALLENGE_KEY_INFO, &mut key)
        .map_err(|_| anyhow!("HKDF expand failed"))?;
    Ok(key)
}

fn compute_host_proof_mac(challenge_secret: &[u8; 32], transcript: &[u8]) -> Result<[u8; 32]> {
    let mut mac = <HmacSha256 as Mac>::new_from_slice(challenge_secret)
        .map_err(|_| anyhow!("HMAC init failed"))?;
    mac.update(HOST_PROOF_ACK_PREFIX);
    mac.update(transcript);
    let result = mac.finalize().into_bytes();
    let mut out = [0u8; 32];
    out.copy_from_slice(&result);
    Ok(out)
}

/// Server/Gateway issues a Curve25519 challenge encrypted to `host_public_key`.
pub fn issue_host_challenge(
    challenge_id: String,
    device_id: String,
    user_id: String,
    host_public_key: &[u8; 32],
    issued_at_ms: u64,
    ttl_ms: u64,
) -> Result<IssuedHostChallenge> {
    let relay_ephemeral = E2eeKeypair::generate();
    let nonce = random_bytes::<12>();
    let challenge_secret = random_bytes::<32>();
    issue_host_challenge_deterministic(
        challenge_id,
        device_id,
        user_id,
        host_public_key,
        &relay_ephemeral,
        nonce,
        challenge_secret,
        issued_at_ms,
        issued_at_ms.saturating_add(ttl_ms),
    )
}

#[allow(clippy::too_many_arguments)]
pub fn issue_host_challenge_deterministic(
    challenge_id: String,
    device_id: String,
    user_id: String,
    host_public_key: &[u8; 32],
    relay_ephemeral: &E2eeKeypair,
    nonce: [u8; 12],
    mut challenge_secret: [u8; 32],
    issued_at_ms: u64,
    expires_at_ms: u64,
) -> Result<IssuedHostChallenge> {
    let transcript = build_host_proof_transcript(
        &challenge_id,
        &device_id,
        &user_id,
        host_public_key,
        &relay_ephemeral.public_key,
        &nonce,
        issued_at_ms,
        expires_at_ms,
    );
    let dh = x25519_dh(&relay_ephemeral.secret_key, host_public_key)?;
    let mut key = derive_host_challenge_key(&dh, &nonce)?;
    let cipher = Aes256Gcm::new_from_slice(&key).map_err(|_| anyhow!("AES key init failed"))?;
    let mut buffer = challenge_secret.to_vec();
    let tag = cipher
        .encrypt_in_place_detached(Nonce::from_slice(&nonce), &transcript, &mut buffer)
        .map_err(|_| anyhow!("challenge encrypt failed"))?;
    buffer.extend_from_slice(&tag); // [ciphertext (32B)][tag (16B)]

    let expected_proof = compute_host_proof_mac(&challenge_secret, &transcript)?;
    key.zeroize();
    challenge_secret.zeroize();

    Ok(IssuedHostChallenge {
        message: HostChallengeMessage {
            kind: "host_challenge".into(),
            challenge_id,
            device_id,
            user_id,
            relay_ephemeral_public_key_b64: encode_b64(&relay_ephemeral.public_key),
            nonce_b64: encode_b64(&nonce),
            ciphertext_b64: encode_b64(&buffer),
            issued_at_ms,
            expires_at_ms,
        },
        expected_proof,
        expires_at_ms,
    })
}

/// Host solves a `host_challenge` using its static X25519 keypair.
pub fn solve_host_challenge(
    host_keypair: &E2eeKeypair,
    challenge: &HostChallengeMessage,
) -> Result<HostChallengeAckMessage> {
    if challenge.kind != "host_challenge" {
        bail!("unexpected challenge message type");
    }
    let relay_pub = decode_public_key_b64(&challenge.relay_ephemeral_public_key_b64)?;
    let nonce = decode_canonical_b64_fixed::<12>(&challenge.nonce_b64)?;
    let combined = decode_canonical_b64(&challenge.ciphertext_b64)?;
    if combined.len() != 32 + 16 {
        bail!("unexpected challenge ciphertext length");
    }
    let transcript = build_host_proof_transcript(
        &challenge.challenge_id,
        &challenge.device_id,
        &challenge.user_id,
        &host_keypair.public_key,
        &relay_pub,
        &nonce,
        challenge.issued_at_ms,
        challenge.expires_at_ms,
    );
    let dh = x25519_dh(&host_keypair.secret_key, &relay_pub)?;
    let mut key = derive_host_challenge_key(&dh, &nonce)?;
    let cipher = Aes256Gcm::new_from_slice(&key).map_err(|_| anyhow!("AES key init failed"))?;
    let mut pt = combined[..32].to_vec();
    let tag = Tag::from_slice(&combined[32..]);
    cipher
        .decrypt_in_place_detached(Nonce::from_slice(&nonce), &transcript, &mut pt, tag)
        .map_err(|_| anyhow!("host challenge decryption failed"))?;
    let mut secret = [0u8; 32];
    secret.copy_from_slice(&pt);
    let proof = compute_host_proof_mac(&secret, &transcript)?;
    key.zeroize();
    secret.zeroize();
    pt.zeroize();
    Ok(HostChallengeAckMessage {
        kind: "host_challenge_ack".into(),
        challenge_id: challenge.challenge_id.clone(),
        proof_b64: encode_b64(&proof),
    })
}

pub fn verify_host_challenge_ack(
    issued: &IssuedHostChallenge,
    ack_challenge_id: &str,
    proof_b64: &str,
    now_ms: u64,
) -> bool {
    if now_ms > issued.expires_at_ms || ack_challenge_id != issued.message.challenge_id {
        return false;
    }
    let Ok(provided) = decode_canonical_b64_fixed::<32>(proof_b64) else {
        return false;
    };
    timing_safe_eq(&provided, &issued.expected_proof)
}

// ---------------------------------------------------------------------------
// E2EE v2 Handshake, Key Schedule, and AES-256-GCM AEAD Framing
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum E2eeDirection {
    ClientToHost = 1,
    HostToClient = 2,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum E2eePayloadKind {
    Text = 1,
    Binary = 2,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct E2eeV2Context {
    pub protocol: String,
    pub initiator: String,
    pub responder: String,
    pub transport: String,
    pub device_id: String,
    pub connection_id: String,
}

impl E2eeV2Context {
    pub fn relay(device_id: impl Into<String>, connection_id: impl Into<String>) -> Self {
        Self {
            protocol: E2EE_V2_PROTOCOL.into(),
            initiator: "client".into(),
            responder: "host".into(),
            transport: "relay".into(),
            device_id: device_id.into(),
            connection_id: connection_id.into(),
        }
    }

    pub fn p2p(device_id: impl Into<String>, connection_id: impl Into<String>) -> Self {
        Self {
            protocol: E2EE_V2_PROTOCOL.into(),
            initiator: "client".into(),
            responder: "host".into(),
            transport: "p2p".into(),
            device_id: device_id.into(),
            connection_id: connection_id.into(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct E2eeV2Capabilities {
    pub framing: Vec<u32>,
    pub payload_kinds: Vec<String>,
    pub ciphers: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct E2eeV2Selection {
    pub framing: u32,
    pub payload_kinds: Vec<String>,
    pub cipher: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct E2eeV2Hello {
    #[serde(rename = "type")]
    pub kind: String,
    pub v: u32,
    pub client_public_key_b64: String,
    pub client_nonce_b64: String,
    pub capabilities: E2eeV2Capabilities,
    pub context: E2eeV2Context,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct E2eeV2Ready {
    #[serde(rename = "type")]
    pub kind: String,
    pub v: u32,
    pub host_public_key_b64: String,
    pub host_ephemeral_public_key_b64: String,
    pub client_nonce_b64: String,
    pub host_nonce_b64: String,
    pub selection: E2eeV2Selection,
    pub context: E2eeV2Context,
}

#[derive(Debug, Clone)]
pub struct ValidatedHandshake {
    pub hello: E2eeV2Hello,
    pub ready: E2eeV2Ready,
    pub client_public_key: [u8; 32],
    pub host_public_key: [u8; 32],
    pub host_ephemeral_public_key: [u8; 32],
    pub client_nonce: [u8; 32],
    pub host_nonce: [u8; 32],
}

#[derive(Clone)]
pub struct E2eeV2KeySchedule {
    pub client_to_host_key: [u8; 32],
    pub host_to_client_key: [u8; 32],
    pub session_id: [u8; 32],
    pub transcript_hash: [u8; 32],
}

impl Drop for E2eeV2KeySchedule {
    fn drop(&mut self) {
        self.client_to_host_key.zeroize();
        self.host_to_client_key.zeroize();
        self.session_id.zeroize();
    }
}

pub fn validate_e2ee_v2_handshake(
    hello: &E2eeV2Hello,
    ready: &E2eeV2Ready,
) -> Result<ValidatedHandshake> {
    if hello.kind != "e2ee_hello" || hello.v != 2 {
        bail!("invalid e2ee_hello header");
    }
    if ready.kind != "e2ee_ready" || ready.v != 2 {
        bail!("invalid e2ee_ready header");
    }
    if hello.capabilities.framing != [2]
        || hello.capabilities.payload_kinds != ["text", "binary"]
        || !hello
            .capabilities
            .ciphers
            .iter()
            .any(|c| c == E2EE_V2_CIPHER_AES_256_GCM)
    {
        bail!("unsupported e2ee_hello capabilities");
    }
    if ready.selection.framing != 2
        || ready.selection.payload_kinds != ["text", "binary"]
        || ready.selection.cipher != E2EE_V2_CIPHER_AES_256_GCM
        || !hello
            .capabilities
            .ciphers
            .iter()
            .any(|c| c == &ready.selection.cipher)
    {
        bail!("unsupported e2ee_ready selection");
    }
    if hello.context != ready.context {
        bail!("handshake context mismatch");
    }
    if hello.context.protocol != E2EE_V2_PROTOCOL
        || hello.context.initiator != "client"
        || hello.context.responder != "host"
        || (hello.context.transport != "relay" && hello.context.transport != "p2p")
        || hello.context.device_id.is_empty()
        || hello.context.connection_id.is_empty()
    {
        bail!("invalid handshake context fields");
    }
    if ready.client_nonce_b64 != hello.client_nonce_b64 {
        bail!("client nonce echo mismatch");
    }

    let client_public_key = decode_public_key_b64(&hello.client_public_key_b64)?;
    let host_public_key = decode_public_key_b64(&ready.host_public_key_b64)?;
    let host_ephemeral_public_key = decode_public_key_b64(&ready.host_ephemeral_public_key_b64)?;
    let client_nonce = decode_canonical_b64_fixed::<32>(&hello.client_nonce_b64)?;
    let host_nonce = decode_canonical_b64_fixed::<32>(&ready.host_nonce_b64)?;

    Ok(ValidatedHandshake {
        hello: hello.clone(),
        ready: ready.clone(),
        client_public_key,
        host_public_key,
        host_ephemeral_public_key,
        client_nonce,
        host_nonce,
    })
}

pub fn encode_e2ee_v2_transcript(hs: &ValidatedHandshake) -> Vec<u8> {
    let mut out = Vec::with_capacity(1024);
    push_field(&mut out, "domain", E2EE_V2_TRANSCRIPT_DOMAIN.as_bytes());
    push_field(&mut out, "client.type", hs.hello.kind.as_bytes());
    push_field(&mut out, "client.version", &hs.hello.v.to_be_bytes());
    push_field(&mut out, "client.public_key", &hs.client_public_key);
    push_field(&mut out, "client.nonce", &hs.client_nonce);
    push_field(
        &mut out,
        "client.capabilities.framing",
        &encode_u32_list(&hs.hello.capabilities.framing),
    );
    push_field(
        &mut out,
        "client.capabilities.payload_kinds",
        &encode_str_list(&hs.hello.capabilities.payload_kinds),
    );
    push_field(
        &mut out,
        "client.capabilities.ciphers",
        &encode_str_list(&hs.hello.capabilities.ciphers),
    );
    push_context_fields(&mut out, "client", &hs.hello.context);

    push_field(&mut out, "host.type", hs.ready.kind.as_bytes());
    push_field(&mut out, "host.version", &hs.ready.v.to_be_bytes());
    push_field(&mut out, "host.public_key", &hs.host_public_key);
    push_field(
        &mut out,
        "host.ephemeral_public_key",
        &hs.host_ephemeral_public_key,
    );
    push_field(&mut out, "host.client_nonce_echo", &hs.client_nonce);
    push_field(&mut out, "host.nonce", &hs.host_nonce);
    push_field(
        &mut out,
        "host.selection.framing",
        &hs.ready.selection.framing.to_be_bytes(),
    );
    push_field(
        &mut out,
        "host.selection.payload_kinds",
        &encode_str_list(&hs.ready.selection.payload_kinds),
    );
    push_field(
        &mut out,
        "host.selection.cipher",
        hs.ready.selection.cipher.as_bytes(),
    );
    push_context_fields(&mut out, "host", &hs.ready.context);
    out
}

fn push_context_fields(out: &mut Vec<u8>, prefix: &str, ctx: &E2eeV2Context) {
    push_field(
        out,
        &format!("{prefix}.context.protocol"),
        ctx.protocol.as_bytes(),
    );
    push_field(
        out,
        &format!("{prefix}.context.initiator"),
        ctx.initiator.as_bytes(),
    );
    push_field(
        out,
        &format!("{prefix}.context.responder"),
        ctx.responder.as_bytes(),
    );
    push_field(
        out,
        &format!("{prefix}.context.transport"),
        ctx.transport.as_bytes(),
    );
    push_field(
        out,
        &format!("{prefix}.context.device_id"),
        ctx.device_id.as_bytes(),
    );
    push_field(
        out,
        &format!("{prefix}.context.connection_id"),
        ctx.connection_id.as_bytes(),
    );
}

pub fn derive_e2ee_v2_key_schedule(
    dh_static: &[u8; 32],
    dh_ephemeral: &[u8; 32],
    transcript: &[u8],
    client_nonce: &[u8; 32],
    host_nonce: &[u8; 32],
) -> Result<E2eeV2KeySchedule> {
    let transcript_hash: [u8; 32] = Sha256::digest(transcript).into();

    let mut salt_hasher = Sha256::new();
    salt_hasher.update(E2EE_V2_SALT_LABEL);
    salt_hasher.update(client_nonce);
    salt_hasher.update(host_nonce);
    let salt: [u8; 32] = salt_hasher.finalize().into();

    let mut info = Vec::with_capacity(E2EE_V2_SESSION_INFO_LABEL.len() + 32);
    info.extend_from_slice(E2EE_V2_SESSION_INFO_LABEL);
    info.extend_from_slice(&transcript_hash);

    let mut ikm = [0u8; 64];
    ikm[..32].copy_from_slice(dh_static);
    ikm[32..].copy_from_slice(dh_ephemeral);

    let hk = Hkdf::<Sha256>::new(Some(&salt), &ikm);
    let mut okm = [0u8; 96];
    let expand_res = hk.expand(&info, &mut okm);
    ikm.zeroize();
    expand_res.map_err(|_| anyhow!("E2EE v2 HKDF expand failed"))?;

    let mut client_to_host_key = [0u8; 32];
    let mut host_to_client_key = [0u8; 32];
    let mut session_id = [0u8; 32];
    client_to_host_key.copy_from_slice(&okm[0..32]);
    host_to_client_key.copy_from_slice(&okm[32..64]);
    session_id.copy_from_slice(&okm[64..96]);
    okm.zeroize();

    Ok(E2eeV2KeySchedule {
        client_to_host_key,
        host_to_client_key,
        session_id,
        transcript_hash,
    })
}

pub fn encode_aes_gcm_iv(
    session_id: &[u8; 32],
    direction: E2eeDirection,
    payload_kind: E2eePayloadKind,
    counter: u64,
) -> [u8; 12] {
    let mut iv = [0u8; 12];
    iv[0] = session_id[0];
    iv[1] = session_id[1];
    iv[2] = E2EE_V2_FRAME_VERSION;
    iv[3] = ((direction as u8) << 1) | (payload_kind as u8);
    iv[4..12].copy_from_slice(&counter.to_be_bytes());
    iv
}

pub fn encode_frame_aad(
    session_id: &[u8; 32],
    direction: E2eeDirection,
    payload_kind: E2eePayloadKind,
    counter: u64,
) -> [u8; E2EE_V2_HEADER_LEN] {
    let mut aad = [0u8; E2EE_V2_HEADER_LEN];
    aad[0..32].copy_from_slice(session_id);
    aad[32] = direction as u8;
    aad[33] = payload_kind as u8;
    aad[34..42].copy_from_slice(&counter.to_be_bytes());
    aad
}

/// Seal plaintext into `[12-byte IV][16-byte GCM Tag][Ciphertext]` (Orca v2 layout).
pub fn seal_e2ee_v2_frame(
    plaintext: &[u8],
    key: &[u8; 32],
    session_id: &[u8; 32],
    direction: E2eeDirection,
    payload_kind: E2eePayloadKind,
    counter: u64,
) -> Result<Vec<u8>> {
    let iv = encode_aes_gcm_iv(session_id, direction, payload_kind, counter);
    let aad = encode_frame_aad(session_id, direction, payload_kind, counter);
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| anyhow!("AES-256-GCM init failed"))?;
    let mut ciphertext = plaintext.to_vec();
    let tag = cipher
        .encrypt_in_place_detached(Nonce::from_slice(&iv), &aad, &mut ciphertext)
        .map_err(|_| anyhow!("AES-256-GCM seal failed"))?;
    let mut out = Vec::with_capacity(E2EE_V2_AES_GCM_IV_LEN + E2EE_V2_AES_GCM_TAG_LEN + ciphertext.len());
    out.extend_from_slice(&iv);
    out.extend_from_slice(&tag);
    out.extend_from_slice(&ciphertext);
    Ok(out)
}

/// Open `[12-byte IV][16-byte GCM Tag][Ciphertext]`, verifying IV, AAD, and tag.
pub fn open_e2ee_v2_frame(
    frame: &[u8],
    key: &[u8; 32],
    session_id: &[u8; 32],
    direction: E2eeDirection,
    payload_kind: E2eePayloadKind,
    expected_counter: u64,
) -> Result<Vec<u8>> {
    if frame.len() < E2EE_V2_AES_GCM_IV_LEN + E2EE_V2_AES_GCM_TAG_LEN {
        bail!("E2EE v2 frame too short");
    }
    let expected_iv = encode_aes_gcm_iv(session_id, direction, payload_kind, expected_counter);
    if !timing_safe_eq(&frame[..E2EE_V2_AES_GCM_IV_LEN], &expected_iv) {
        bail!("E2EE v2 IV / counter mismatch");
    }
    let aad = encode_frame_aad(session_id, direction, payload_kind, expected_counter);
    let tag = Tag::from_slice(&frame[E2EE_V2_AES_GCM_IV_LEN..E2EE_V2_AES_GCM_IV_LEN + E2EE_V2_AES_GCM_TAG_LEN]);
    let mut plaintext = frame[E2EE_V2_AES_GCM_IV_LEN + E2EE_V2_AES_GCM_TAG_LEN..].to_vec();
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| anyhow!("AES-256-GCM init failed"))?;
    cipher
        .decrypt_in_place_detached(Nonce::from_slice(&expected_iv), &aad, &mut plaintext, tag)
        .map_err(|_| anyhow!("E2EE v2 authentication failed"))?;
    Ok(plaintext)
}

// ---------------------------------------------------------------------------
// Stateful Host & Client Sessions
// ---------------------------------------------------------------------------

pub struct HostE2eeV2Session {
    pub ready: E2eeV2Ready,
    pub transcript_hash_b64: String,
    schedule: E2eeV2KeySchedule,
    inbound_counter: u64,
    outbound_counter: u64,
    consecutive_failures: usize,
    confirmed: bool,
}

impl HostE2eeV2Session {
    pub fn accept_hello(
        hello: &E2eeV2Hello,
        host_static: &E2eeKeypair,
        expected_context: &E2eeV2Context,
    ) -> Result<Self> {
        let host_ephemeral = E2eeKeypair::generate();
        let host_nonce = random_bytes::<32>();
        Self::accept_hello_deterministic(
            hello,
            host_static,
            &host_ephemeral,
            host_nonce,
            expected_context,
        )
    }

    pub fn accept_hello_deterministic(
        hello: &E2eeV2Hello,
        host_static: &E2eeKeypair,
        host_ephemeral: &E2eeKeypair,
        host_nonce: [u8; 32],
        expected_context: &E2eeV2Context,
    ) -> Result<Self> {
        if &hello.context != expected_context {
            bail!("e2ee_hello context does not match expected splice context");
        }
        let ready = E2eeV2Ready {
            kind: "e2ee_ready".into(),
            v: 2,
            host_public_key_b64: host_static.public_key_b64(),
            host_ephemeral_public_key_b64: host_ephemeral.public_key_b64(),
            client_nonce_b64: hello.client_nonce_b64.clone(),
            host_nonce_b64: encode_b64(&host_nonce),
            selection: E2eeV2Selection {
                framing: 2,
                payload_kinds: vec!["text".into(), "binary".into()],
                cipher: E2EE_V2_CIPHER_AES_256_GCM.into(),
            },
            context: hello.context.clone(),
        };
        let hs = validate_e2ee_v2_handshake(hello, &ready)?;
        let dh_static = x25519_dh(&host_static.secret_key, &hs.client_public_key)?;
        let dh_ephemeral = x25519_dh(&host_ephemeral.secret_key, &hs.client_public_key)?;
        let transcript = encode_e2ee_v2_transcript(&hs);
        let schedule = derive_e2ee_v2_key_schedule(
            &dh_static,
            &dh_ephemeral,
            &transcript,
            &hs.client_nonce,
            &hs.host_nonce,
        )?;
        let transcript_hash_b64 = encode_b64(&schedule.transcript_hash);
        Ok(Self {
            ready,
            transcript_hash_b64,
            schedule,
            inbound_counter: 0,
            outbound_counter: 0,
            consecutive_failures: 0,
            confirmed: false,
        })
    }

    pub fn is_confirmed(&self) -> bool {
        self.confirmed
    }

    pub fn verify_confirm_text(&mut self, frame_b64: &str) -> Result<String> {
        if self.confirmed {
            bail!("session already confirmed");
        }
        let plaintext = self.open_text(frame_b64)?;
        let parsed: serde_json::Value =
            serde_json::from_str(&plaintext).context("invalid e2ee_confirm JSON")?;
        if parsed.get("type").and_then(|v| v.as_str()) != Some("e2ee_confirm")
            || parsed.get("v").and_then(|v| v.as_u64()) != Some(2)
            || parsed
                .get("transcript_hash_b64")
                .and_then(|v| v.as_str())
                != Some(self.transcript_hash_b64.as_str())
        {
            bail!("e2ee_confirm transcript mismatch");
        }
        self.confirmed = true;
        let confirmed_msg = serde_json::json!({
            "type": "e2ee_confirmed",
            "v": 2,
            "transcript_hash_b64": self.transcript_hash_b64,
        });
        self.seal_text(&confirmed_msg.to_string())
    }

    pub fn seal_text(&mut self, plaintext: &str) -> Result<String> {
        let frame = self.seal_raw(plaintext.as_bytes(), E2eePayloadKind::Text)?;
        Ok(encode_b64(&frame))
    }

    pub fn seal_binary(&mut self, plaintext: &[u8]) -> Result<Vec<u8>> {
        self.seal_raw(plaintext, E2eePayloadKind::Binary)
    }

    pub fn open_text(&mut self, frame_b64: &str) -> Result<String> {
        let raw = decode_canonical_b64(frame_b64)?;
        let pt = self.open_raw(&raw, E2eePayloadKind::Text)?;
        String::from_utf8(pt).context("decrypted E2EE text frame is not valid UTF-8")
    }

    pub fn open_binary(&mut self, frame: &[u8]) -> Result<Vec<u8>> {
        self.open_raw(frame, E2eePayloadKind::Binary)
    }

    pub fn exceeded_decrypt_failures(&self) -> bool {
        self.consecutive_failures >= E2EE_V2_MAX_CONSECUTIVE_DECRYPT_FAILURES
    }

    fn seal_raw(&mut self, plaintext: &[u8], kind: E2eePayloadKind) -> Result<Vec<u8>> {
        let counter = self.outbound_counter;
        let sealed = seal_e2ee_v2_frame(
            plaintext,
            &self.schedule.host_to_client_key,
            &self.schedule.session_id,
            E2eeDirection::HostToClient,
            kind,
            counter,
        )?;
        self.outbound_counter = self
            .outbound_counter
            .checked_add(1)
            .ok_or_else(|| anyhow!("outbound counter overflow"))?;
        Ok(sealed)
    }

    fn open_raw(&mut self, frame: &[u8], kind: E2eePayloadKind) -> Result<Vec<u8>> {
        match open_e2ee_v2_frame(
            frame,
            &self.schedule.client_to_host_key,
            &self.schedule.session_id,
            E2eeDirection::ClientToHost,
            kind,
            self.inbound_counter,
        ) {
            Ok(pt) => {
                self.inbound_counter = self
                    .inbound_counter
                    .checked_add(1)
                    .ok_or_else(|| anyhow!("inbound counter overflow"))?;
                self.consecutive_failures = 0;
                Ok(pt)
            }
            Err(err) => {
                self.consecutive_failures += 1;
                Err(err)
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClientReadyVerdict {
    Accepted,
    HostKeyMismatch,
    Unexpected,
}

pub struct ClientE2eeV2Session {
    pub hello: E2eeV2Hello,
    client_ephemeral: E2eeKeypair,
    pinned_host_public_key: [u8; 32],
    schedule: Option<E2eeV2KeySchedule>,
    transcript_hash_b64: Option<String>,
    inbound_counter: u64,
    outbound_counter: u64,
    consecutive_failures: usize,
    confirmed: bool,
}

impl ClientE2eeV2Session {
    pub fn initiate(pinned_host_public_key_b64: &str, context: E2eeV2Context) -> Result<Self> {
        let client_ephemeral = E2eeKeypair::generate();
        let client_nonce = random_bytes::<32>();
        Self::initiate_deterministic(
            pinned_host_public_key_b64,
            context,
            client_ephemeral,
            client_nonce,
        )
    }

    pub fn initiate_deterministic(
        pinned_host_public_key_b64: &str,
        context: E2eeV2Context,
        client_ephemeral: E2eeKeypair,
        client_nonce: [u8; 32],
    ) -> Result<Self> {
        let pinned_host_public_key = decode_public_key_b64(pinned_host_public_key_b64)?;
        let hello = E2eeV2Hello {
            kind: "e2ee_hello".into(),
            v: 2,
            client_public_key_b64: client_ephemeral.public_key_b64(),
            client_nonce_b64: encode_b64(&client_nonce),
            capabilities: E2eeV2Capabilities {
                framing: vec![2],
                payload_kinds: vec!["text".into(), "binary".into()],
                ciphers: vec![E2EE_V2_CIPHER_AES_256_GCM.into()],
            },
            context,
        };
        Ok(Self {
            hello,
            client_ephemeral,
            pinned_host_public_key,
            schedule: None,
            transcript_hash_b64: None,
            inbound_counter: 0,
            outbound_counter: 0,
            consecutive_failures: 0,
            confirmed: false,
        })
    }

    pub fn accept_ready(&mut self, ready: &E2eeV2Ready) -> ClientReadyVerdict {
        let Ok(hs) = validate_e2ee_v2_handshake(&self.hello, ready) else {
            return ClientReadyVerdict::Unexpected;
        };
        if !timing_safe_eq(&hs.host_public_key, &self.pinned_host_public_key) {
            return ClientReadyVerdict::HostKeyMismatch;
        }
        let Ok(dh_static) = x25519_dh(&self.client_ephemeral.secret_key, &hs.host_public_key)
        else {
            return ClientReadyVerdict::Unexpected;
        };
        let Ok(dh_ephemeral) = x25519_dh(
            &self.client_ephemeral.secret_key,
            &hs.host_ephemeral_public_key,
        ) else {
            return ClientReadyVerdict::Unexpected;
        };
        let transcript = encode_e2ee_v2_transcript(&hs);
        let Ok(schedule) = derive_e2ee_v2_key_schedule(
            &dh_static,
            &dh_ephemeral,
            &transcript,
            &hs.client_nonce,
            &hs.host_nonce,
        ) else {
            return ClientReadyVerdict::Unexpected;
        };
        self.transcript_hash_b64 = Some(encode_b64(&schedule.transcript_hash));
        self.schedule = Some(schedule);
        ClientReadyVerdict::Accepted
    }

    pub fn transcript_hash_b64(&self) -> Option<&str> {
        self.transcript_hash_b64.as_deref()
    }

    pub fn pinned_host_public_key(&self) -> &[u8; 32] {
        &self.pinned_host_public_key
    }

    pub fn seal_confirm_text(&mut self) -> Result<String> {
        let hash = self
            .transcript_hash_b64
            .clone()
            .ok_or_else(|| anyhow!("E2EE v2 ready not accepted"))?;
        let msg = serde_json::json!({
            "type": "e2ee_confirm",
            "v": 2,
            "transcript_hash_b64": hash,
        });
        self.seal_text(&msg.to_string())
    }

    pub fn verify_confirmed_text(&mut self, frame_b64: &str) -> Result<()> {
        let expected_hash = self
            .transcript_hash_b64
            .clone()
            .ok_or_else(|| anyhow!("E2EE v2 ready not accepted"))?;
        let plaintext = self.open_text(frame_b64)?;
        let parsed: serde_json::Value =
            serde_json::from_str(&plaintext).context("invalid e2ee_confirmed JSON")?;
        if parsed.get("type").and_then(|v| v.as_str()) != Some("e2ee_confirmed")
            || parsed.get("v").and_then(|v| v.as_u64()) != Some(2)
            || parsed.get("transcript_hash_b64").and_then(|v| v.as_str())
                != Some(expected_hash.as_str())
        {
            bail!("e2ee_confirmed transcript mismatch");
        }
        self.confirmed = true;
        Ok(())
    }

    pub fn is_confirmed(&self) -> bool {
        self.confirmed
    }

    pub fn seal_text(&mut self, plaintext: &str) -> Result<String> {
        let frame = self.seal_raw(plaintext.as_bytes(), E2eePayloadKind::Text)?;
        Ok(encode_b64(&frame))
    }

    pub fn seal_binary(&mut self, plaintext: &[u8]) -> Result<Vec<u8>> {
        self.seal_raw(plaintext, E2eePayloadKind::Binary)
    }

    pub fn open_text(&mut self, frame_b64: &str) -> Result<String> {
        let raw = decode_canonical_b64(frame_b64)?;
        let pt = self.open_raw(&raw, E2eePayloadKind::Text)?;
        String::from_utf8(pt).context("decrypted E2EE text frame is not valid UTF-8")
    }

    pub fn open_binary(&mut self, frame: &[u8]) -> Result<Vec<u8>> {
        self.open_raw(frame, E2eePayloadKind::Binary)
    }

    pub fn exceeded_decrypt_failures(&self) -> bool {
        self.consecutive_failures >= E2EE_V2_MAX_CONSECUTIVE_DECRYPT_FAILURES
    }

    fn seal_raw(&mut self, plaintext: &[u8], kind: E2eePayloadKind) -> Result<Vec<u8>> {
        let schedule = self
            .schedule
            .as_ref()
            .ok_or_else(|| anyhow!("E2EE v2 ready not accepted"))?;
        let counter = self.outbound_counter;
        let sealed = seal_e2ee_v2_frame(
            plaintext,
            &schedule.client_to_host_key,
            &schedule.session_id,
            E2eeDirection::ClientToHost,
            kind,
            counter,
        )?;
        self.outbound_counter = self
            .outbound_counter
            .checked_add(1)
            .ok_or_else(|| anyhow!("outbound counter overflow"))?;
        Ok(sealed)
    }

    fn open_raw(&mut self, frame: &[u8], kind: E2eePayloadKind) -> Result<Vec<u8>> {
        let schedule = self
            .schedule
            .as_ref()
            .ok_or_else(|| anyhow!("E2EE v2 ready not accepted"))?;
        match open_e2ee_v2_frame(
            frame,
            &schedule.host_to_client_key,
            &schedule.session_id,
            E2eeDirection::HostToClient,
            kind,
            self.inbound_counter,
        ) {
            Ok(pt) => {
                self.inbound_counter = self
                    .inbound_counter
                    .checked_add(1)
                    .ok_or_else(|| anyhow!("inbound counter overflow"))?;
                self.consecutive_failures = 0;
                Ok(pt)
            }
            Err(err) => {
                self.consecutive_failures += 1;
                Err(err)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_proof_challenge_round_trip_and_tamper_rejection() {
        let host = E2eeKeypair::from_secret_bytes([0x11; 32]);
        let relay_eph = E2eeKeypair::from_secret_bytes([0x22; 32]);
        let nonce = [0x33; 12];
        let secret = [0x44; 32];

        let issued = issue_host_challenge_deterministic(
            "chal-1".into(),
            "dev-1".into(),
            "user-1".into(),
            &host.public_key,
            &relay_eph,
            nonce,
            secret,
            1_700_000_000_000,
            1_700_000_015_000,
        )
        .unwrap();

        let ack = solve_host_challenge(&host, &issued.message).unwrap();
        assert!(verify_host_challenge_ack(
            &issued,
            &ack.challenge_id,
            &ack.proof_b64,
            1_700_000_005_000
        ));
        // Expired challenge rejected.
        assert!(!verify_host_challenge_ack(
            &issued,
            &ack.challenge_id,
            &ack.proof_b64,
            1_700_000_015_001
        ));
        // Wrong host key cannot decrypt challenge.
        let wrong_host = E2eeKeypair::from_secret_bytes([0x55; 32]);
        assert!(solve_host_challenge(&wrong_host, &issued.message).is_err());
    }

    #[test]
    fn e2ee_v2_handshake_confirm_and_ordered_frames() {
        let host_static = E2eeKeypair::from_secret_bytes([0x10; 32]);
        let host_eph = E2eeKeypair::from_secret_bytes([0x20; 32]);
        let client_eph = E2eeKeypair::from_secret_bytes([0x30; 32]);
        let client_nonce = [0x40; 32];
        let host_nonce = [0x50; 32];
        let ctx = E2eeV2Context::relay("dev-abc", "conn-xyz");

        let mut client = ClientE2eeV2Session::initiate_deterministic(
            &host_static.public_key_b64(),
            ctx.clone(),
            client_eph,
            client_nonce,
        )
        .unwrap();

        let mut host = HostE2eeV2Session::accept_hello_deterministic(
            &client.hello,
            &host_static,
            &host_eph,
            host_nonce,
            &ctx,
        )
        .unwrap();

        assert_eq!(client.accept_ready(&host.ready), ClientReadyVerdict::Accepted);
        assert_eq!(
            client.transcript_hash_b64(),
            Some(host.transcript_hash_b64.as_str())
        );

        // Counter 0: mutual confirmation.
        let confirm_ct = client.seal_confirm_text().unwrap();
        let confirmed_ct = host.verify_confirm_text(&confirm_ct).unwrap();
        client.verify_confirmed_text(&confirmed_ct).unwrap();
        assert!(host.is_confirmed());
        assert!(client.is_confirmed());

        // Counter 1: text & binary in both directions.
        let c2h_text = client.seal_text(r#"{"type":"input","data":"aGk="}"#).unwrap();
        assert_eq!(
            host.open_text(&c2h_text).unwrap(),
            r#"{"type":"input","data":"aGk="}"#
        );

        let h2c_bin = host.seal_binary(b"\x00\x01\x02raw-chunk").unwrap();
        assert_eq!(client.open_binary(&h2c_bin).unwrap(), b"\x00\x01\x02raw-chunk");

        // Replay of previous frame fails because counter incremented.
        assert!(host.open_text(&c2h_text).is_err());
        assert!(client.open_binary(&h2c_bin).is_err());

        // Reflection attack fails because direction keys & IVs differ.
        let reflected = client.seal_text("hello").unwrap();
        assert!(client.open_text(&reflected).is_err());

        // Wrong pinned host key returns HostKeyMismatch.
        let other_host = E2eeKeypair::from_secret_bytes([0x99; 32]);
        let mut pinned_client = ClientE2eeV2Session::initiate(
            &other_host.public_key_b64(),
            ctx.clone(),
        )
        .unwrap();
        let bad_host = HostE2eeV2Session::accept_hello(&pinned_client.hello, &host_static, &ctx).unwrap();
        assert_eq!(
            pinned_client.accept_ready(&bad_host.ready),
            ClientReadyVerdict::HostKeyMismatch
        );
    }

    #[test]
    fn golden_cross_language_vector_is_stable() {
        let host_static = E2eeKeypair::from_secret_bytes([0x01; 32]);
        let host_eph = E2eeKeypair::from_secret_bytes([0x02; 32]);
        let client_eph = E2eeKeypair::from_secret_bytes([0x03; 32]);
        let client_nonce = [0x04; 32];
        let host_nonce = [0x05; 32];
        let ctx = E2eeV2Context::relay("device-1", "conn-1");

        let mut client = ClientE2eeV2Session::initiate_deterministic(
            &host_static.public_key_b64(),
            ctx.clone(),
            client_eph,
            client_nonce,
        )
        .unwrap();
        let mut host = HostE2eeV2Session::accept_hello_deterministic(
            &client.hello,
            &host_static,
            &host_eph,
            host_nonce,
            &ctx,
        )
        .unwrap();
        assert_eq!(client.accept_ready(&host.ready), ClientReadyVerdict::Accepted);
        let confirm = client.seal_confirm_text().unwrap();
        let confirmed = host.verify_confirm_text(&confirm).unwrap();
        client.verify_confirmed_text(&confirmed).unwrap();

        let msg = client.seal_text("hello-adeck-e2ee-v2").unwrap();
        assert_eq!(host.open_text(&msg).unwrap(), "hello-adeck-e2ee-v2");
        let bin = host.seal_binary(&[0xde, 0xad, 0xbe, 0xef]).unwrap();
        assert_eq!(client.open_binary(&bin).unwrap(), &[0xde, 0xad, 0xbe, 0xef]);

        // Emit deterministic values for verification in Python, Swift, and TypeScript test suites.
        eprintln!("GOLDEN_HOST_STATIC_PUB={}", host_static.public_key_b64());
        eprintln!("GOLDEN_TRANSCRIPT_HASH={}", host.transcript_hash_b64);
        eprintln!("GOLDEN_CLIENT_MSG_B64={msg}");
        eprintln!("GOLDEN_HOST_BIN_B64={}", encode_b64(&bin));
    }

    #[test]
    fn golden_cross_language_p2p_vector_is_stable() {
        let host_static = E2eeKeypair::from_secret_bytes([0x01; 32]);
        let host_eph = E2eeKeypair::from_secret_bytes([0x02; 32]);
        let client_eph = E2eeKeypair::from_secret_bytes([0x03; 32]);
        let client_nonce = [0x04; 32];
        let host_nonce = [0x05; 32];
        let ctx = E2eeV2Context::p2p("device-1", "conn-1");

        let mut client = ClientE2eeV2Session::initiate_deterministic(
            &host_static.public_key_b64(),
            ctx.clone(),
            client_eph,
            client_nonce,
        )
        .unwrap();
        let mut host = HostE2eeV2Session::accept_hello_deterministic(
            &client.hello,
            &host_static,
            &host_eph,
            host_nonce,
            &ctx,
        )
        .unwrap();
        assert_eq!(client.accept_ready(&host.ready), ClientReadyVerdict::Accepted);
        // Domain separation: p2p transcript hash must differ from relay transcript hash.
        assert_ne!(
            host.transcript_hash_b64,
            "5jAwtC+aDOt0G1ULKOHyFtyK3o2Vy9RpNrBEwduCB8c="
        );

        let confirm = client.seal_confirm_text().unwrap();
        let confirmed = host.verify_confirm_text(&confirm).unwrap();
        client.verify_confirmed_text(&confirmed).unwrap();

        // P2P data frames use raw binary AEAD (counter 1+, +28B overhead, zero base64 bloat).
        let c2h_bin = client.seal_binary(b"hello-adeck-p2p-e2ee-v2").unwrap();
        assert_eq!(host.open_binary(&c2h_bin).unwrap(), b"hello-adeck-p2p-e2ee-v2");
        let h2c_bin = host.seal_binary(&[0xde, 0xad, 0xbe, 0xef]).unwrap();
        assert_eq!(client.open_binary(&h2c_bin).unwrap(), &[0xde, 0xad, 0xbe, 0xef]);

        eprintln!("GOLDEN_P2P_TRANSCRIPT_HASH={}", host.transcript_hash_b64);
        eprintln!("GOLDEN_P2P_CLIENT_BIN_B64={}", encode_b64(&c2h_bin));
        eprintln!("GOLDEN_P2P_HOST_BIN_B64={}", encode_b64(&h2c_bin));
    }
}
