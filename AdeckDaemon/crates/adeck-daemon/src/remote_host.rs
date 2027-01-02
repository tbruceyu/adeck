//! Unified Cloud Remote Host & WebRTC P2P Session Coordinator for AdeckDaemon.
//!
//! Speaks the canonical Adeck Server host protocol (`/api/devices/register` +
//! `/api/ws/desktop`) so AdeckDaemon acts as the unified remote host for:
//! - Mounted external providers (e.g. macOS `Adeck.app` terminals & CLI agents)
//! - Native AdeckDaemon bots/channels, dispatches, sessions, and approvals
//! - Per-terminal WebRTC P2P (`attach`) and unified device-level P2P (`device_attach`)

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use adeck_protocol::ADECK_DAEMON_HOST_CAPABILITIES as HOST_CAPABILITIES;
use adeck_protocol::e2ee::{
    E2eeKeypair, E2eeV2Context, E2eeV2Hello, HostChallengeMessage, HostE2eeV2Session,
    decode_canonical_b64_fixed, solve_host_challenge,
};
use anyhow::{Context, Result};
use base64::Engine as _;
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use adeck_daemon_core::{ChannelKind, StateStore};
use adeck_daemon_runtime::{
    CoordinatorTurnRequest, EventBus, ExecutionBroker, HookWorkerServer,
    is_coordinator_turn_canceled,
};
use tokio::sync::mpsc;
use tokio_tungstenite::connect_async;
use tokio_tungstenite::tungstenite::Message as WsMessage;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::HeaderValue;
use tracing::{debug, info, warn};
use uuid::Uuid;

use adeck_daemon_core::CloudSessionCredentials;
use crate::agent_api::{AgentCoreService, LocalAgentDetailRequest};
use crate::cloud_ext::CloudExtension;
use crate::provider_registry::{ProviderRegistry, ProviderUpdateEvent};
use crate::remote_peer::{PeerEvent, RemoteWebRtcPeer};

#[derive(Debug, Clone, Serialize, Deserialize)]
struct KeypairFile {
    v: u32,
    public_key_b64: String,
    secret_key_b64: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct RemoteHostPersistedConfig {
    #[serde(default = "default_true")]
    enabled: bool,
    #[serde(default = "default_true")]
    bots_enabled: bool,
    #[serde(default)]
    device_label: Option<String>,
    #[serde(default)]
    installation_id: Option<String>,
}

fn default_true() -> bool {
    true
}

impl Default for RemoteHostPersistedConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            bots_enabled: true,
            device_label: None,
            installation_id: None,
        }
    }
}

fn remote_host_config_path(data_dir: &Path) -> PathBuf {
    data_dir.join("remote-host-config.json")
}

fn load_remote_host_config(data_dir: &Path) -> RemoteHostPersistedConfig {
    let env_disabled = std::env::var("ADECK_DAEMON_REMOTE_HOST_ENABLED")
        .ok()
        .is_some_and(|v| v == "0" || v.eq_ignore_ascii_case("false"));
    let path = remote_host_config_path(data_dir);
    let mut cfg = std::fs::read_to_string(&path)
        .ok()
        .and_then(|raw| serde_json::from_str::<RemoteHostPersistedConfig>(&raw).ok())
        .unwrap_or_default();
    if env_disabled {
        cfg.enabled = false;
    }
    cfg
}

fn save_remote_host_config(data_dir: &Path, cfg: &RemoteHostPersistedConfig) -> Result<()> {
    std::fs::create_dir_all(data_dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(data_dir, std::fs::Permissions::from_mode(0o700));
    }
    let path = remote_host_config_path(data_dir);
    let tmp = data_dir.join(format!("remote-host-config.json.tmp.{}", Uuid::new_v4()));
    let encoded = serde_json::to_string_pretty(cfg)?;
    std::fs::write(&tmp, encoded)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
    }
    std::fs::rename(&tmp, &path)?;
    Ok(())
}

fn write_e2ee_keypair(data_dir: &Path, keypair: &E2eeKeypair) -> Result<()> {
    std::fs::create_dir_all(data_dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(data_dir, std::fs::Permissions::from_mode(0o700));
    }
    let path = data_dir.join("e2ee-keypair.json");
    let payload = KeypairFile {
        v: 1,
        public_key_b64: keypair.public_key_b64(),
        secret_key_b64: keypair.secret_key_b64(),
    };
    let tmp = data_dir.join(format!("e2ee-keypair.json.tmp.{}", Uuid::new_v4()));
    let encoded = serde_json::to_string_pretty(&payload)?;
    std::fs::write(&tmp, encoded)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
    }
    std::fs::rename(&tmp, &path)?;
    Ok(())
}

fn import_e2ee_keypair_if_different(data_dir: &Path, secret_key_b64: &str) -> Result<bool> {
    let secret = decode_canonical_b64_fixed::<32>(secret_key_b64)
        .context("invalid e2ee_secret_key_b64 (expected canonical base64 of 32 bytes)")?;
    let incoming = E2eeKeypair::from_secret_bytes(secret);
    if let Ok(existing) = load_or_create_e2ee_keypair(data_dir)
        && existing.public_key == incoming.public_key
    {
        return Ok(false);
    }
    write_e2ee_keypair(data_dir, &incoming)?;
    Ok(true)
}

fn load_or_create_e2ee_keypair(data_dir: &Path) -> Result<E2eeKeypair> {
    let path = data_dir.join("e2ee-keypair.json");
    if path.exists() {
        let raw = std::fs::read_to_string(&path)
            .with_context(|| format!("refusing to regenerate unreadable E2EE keypair at {}", path.display()))?;
        if let Ok(parsed) = serde_json::from_str::<KeypairFile>(&raw)
            && parsed.v == 1
            && let Ok(secret) = decode_canonical_b64_fixed::<32>(&parsed.secret_key_b64)
        {
            return Ok(E2eeKeypair::from_secret_bytes(secret));
        }
        warn!(path = %path.display(), "corrupted E2EE keypair file; regenerating");
    }
    let keypair = E2eeKeypair::generate();
    write_e2ee_keypair(data_dir, &keypair)?;
    Ok(keypair)
}

#[derive(Debug, Clone, Serialize)]
pub struct RemoteHostStatus {
    pub enabled: bool,
    pub bots_enabled: bool,
    pub connected: bool,
    pub server_url: Option<String>,
    pub server_device_id: Option<String>,
    pub installation_id: Option<String>,
    pub device_label: Option<String>,
    pub host_e2ee_public_key_b64: Option<String>,
    pub host_e2ee_fingerprint: Option<String>,
    pub active_sessions: usize,
    pub active_p2p_sessions: usize,
    pub active_processing: usize,
    pub mounted_provider_count: usize,
    pub credential_source: Option<String>,
    pub username: Option<String>,
    pub last_error: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct RemoteHostConfigPatch {
    pub enabled: Option<bool>,
    pub bots_enabled: Option<bool>,
    pub device_label: Option<String>,
    pub installation_id: Option<String>,
    pub e2ee_secret_key_b64: Option<String>,
}

#[derive(Default)]
struct StatusInner {
    enabled: bool,
    bots_enabled: bool,
    connected: bool,
    server_url: Option<String>,
    server_device_id: Option<String>,
    installation_id: Option<String>,
    active_installation_id: Option<String>,
    device_label: Option<String>,
    host_e2ee_public_key_b64: Option<String>,
    host_e2ee_fingerprint: Option<String>,
    active_sessions: usize,
    active_p2p_sessions: usize,
    credential_source: Option<String>,
    username: Option<String>,
    last_error: Option<String>,
}

enum SessionControl {
    Signal(Value),
    OpenSplice {
        relay_path: String,
        ticket: String,
        early_e2ee_hello: Option<String>,
    },
    Detach,
}

enum SpliceOutbound {
    Json(Value),
    Binary(Vec<u8>),
}

enum SpliceEvent {
    Ready,
    Message(Value),
    #[allow(dead_code)]
    Binary(Vec<u8>),
    Closed(String),
}

pub struct RemoteHostManager {
    data_dir: PathBuf,
    store: Arc<StateStore>,
    events: EventBus,
    cloud: Arc<dyn CloudExtension>,
    providers: Arc<ProviderRegistry>,
    broker: Arc<ExecutionBroker>,
    ingress: Arc<HookWorkerServer>,
    agent_core: Arc<AgentCoreService>,
    adeck_daemon_bin: String,
    bridge_control_socket: String,
    bridge_base_url: Option<String>,
    identity_lock: tokio::sync::Mutex<()>,
    config_generation: AtomicU64,
    status: Mutex<StatusInner>,
}

impl RemoteHostManager {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        data_dir: PathBuf,
        store: Arc<StateStore>,
        events: EventBus,
        cloud: Arc<dyn CloudExtension>,
        providers: Arc<ProviderRegistry>,
        broker: Arc<ExecutionBroker>,
        ingress: Arc<HookWorkerServer>,
        agent_core: Arc<AgentCoreService>,
        adeck_daemon_bin: String,
        bridge_control_socket: String,
        bridge_base_url: Option<String>,
    ) -> Arc<Self> {
        let cfg = load_remote_host_config(&data_dir);
        let persisted_installation_id = cfg
            .installation_id
            .as_deref()
            .and_then(|raw| Uuid::parse_str(raw.trim()).ok())
            .map(|u| u.to_string());
        let initial_kp = load_or_create_e2ee_keypair(&data_dir).ok();
        Arc::new(Self {
            data_dir,
            store,
            events,
            cloud,
            providers,
            broker,
            ingress,
            agent_core,
            adeck_daemon_bin,
            bridge_control_socket,
            bridge_base_url,
            identity_lock: tokio::sync::Mutex::new(()),
            config_generation: AtomicU64::new(0),
            status: Mutex::new(StatusInner {
                enabled: cfg.enabled,
                bots_enabled: cfg.bots_enabled,
                installation_id: persisted_installation_id,
                device_label: cfg.device_label,
                host_e2ee_public_key_b64: initial_kp.as_ref().map(E2eeKeypair::public_key_b64),
                host_e2ee_fingerprint: initial_kp.as_ref().map(E2eeKeypair::short_fingerprint),
                ..Default::default()
            }),
        })
    }

    pub fn status(&self) -> RemoteHostStatus {
        let active_processing =
            crate::state::active_running_session_ids(&self.store, &self.broker).len();
        let guard = self.status.lock().unwrap();
        RemoteHostStatus {
            enabled: guard.enabled,
            bots_enabled: guard.bots_enabled,
            connected: guard.connected,
            server_url: guard.server_url.clone(),
            server_device_id: guard.server_device_id.clone(),
            installation_id: guard
                .installation_id
                .clone()
                .or_else(|| guard.active_installation_id.clone()),
            device_label: guard.device_label.clone(),
            host_e2ee_public_key_b64: guard.host_e2ee_public_key_b64.clone(),
            host_e2ee_fingerprint: guard.host_e2ee_fingerprint.clone(),
            active_sessions: guard.active_sessions,
            active_p2p_sessions: guard.active_p2p_sessions,
            active_processing,
            mounted_provider_count: self.providers.list_providers().len(),
            credential_source: guard.credential_source.clone(),
            username: guard.username.clone(),
            last_error: guard.last_error.clone(),
        }
    }

    fn effective_installation_id(&self, creds: &CloudSessionCredentials) -> String {
        if let Some(override_id) = self.status.lock().unwrap().installation_id.as_deref()
            && let Ok(parsed) = Uuid::parse_str(override_id.trim())
        {
            return parsed.to_string();
        }
        creds.resolved_installation_id()
    }

    fn emit_status_changed(&self) {
        let status = self.status();
        if let Ok(payload) = serde_json::to_value(&status) {
            self.events.emit_ephemeral(
                "remote_host.status_changed",
                None,
                None,
                None,
                payload,
            );
        }
    }

    fn advertised_capabilities(&self) -> Vec<&'static str> {
        let bots_enabled = self.status.lock().unwrap().bots_enabled;
        HOST_CAPABILITIES
            .iter()
            .copied()
            .filter(|cap| bots_enabled || !matches!(*cap, "bots_v1" | "adeck_daemon_v1"))
            .collect()
    }

    pub async fn apply_config(&self, patch: RemoteHostConfigPatch) -> Result<RemoteHostStatus> {
        let normalized_installation_id: Option<Option<String>> = match patch.installation_id {
            Some(raw) => {
                let trimmed = raw.trim();
                if trimmed.is_empty() {
                    Some(None)
                } else {
                    let parsed = Uuid::parse_str(trimmed)
                        .context("invalid installation_id (expected RFC 4122 UUID)")?;
                    Some(Some(parsed.to_string()))
                }
            }
            None => None,
        };

        // Serialize identity (installation_id + e2ee-keypair.json) mutations against
        // connection startup snapshots so a reconnect never registers a mismatched pair.
        let identity_guard = self.identity_lock.lock().await;
        let mut needs_reconnect = false;
        let mut label_to_sync: Option<String> = None;

        if let Some(ref secret_b64) = patch.e2ee_secret_key_b64 {
            let trimmed = secret_b64.trim();
            if !trimmed.is_empty() {
                let data_dir = self.data_dir.clone();
                let owned = trimmed.to_string();
                let changed = tokio::task::spawn_blocking(move || {
                    import_e2ee_keypair_if_different(&data_dir, &owned)
                })
                .await
                .context("keypair import task panicked")??;
                let data_dir_reload = self.data_dir.clone();
                if let Ok(Ok(kp)) =
                    tokio::task::spawn_blocking(move || load_or_create_e2ee_keypair(&data_dir_reload))
                        .await
                {
                    let mut guard = self.status.lock().unwrap();
                    guard.host_e2ee_public_key_b64 = Some(kp.public_key_b64());
                    guard.host_e2ee_fingerprint = Some(kp.short_fingerprint());
                }
                if changed {
                    needs_reconnect = true;
                }
            }
        }

        let persisted = {
            let mut guard = self.status.lock().unwrap();
            if let Some(enabled) = patch.enabled
                && guard.enabled != enabled
            {
                guard.enabled = enabled;
                needs_reconnect = true;
            }
            if let Some(bots_enabled) = patch.bots_enabled
                && guard.bots_enabled != bots_enabled
            {
                guard.bots_enabled = bots_enabled;
                needs_reconnect = true;
            }
            if let Some(next_install) = normalized_installation_id
                && guard.installation_id != next_install
            {
                guard.installation_id = next_install;
                needs_reconnect = true;
            }
            if let Some(label_raw) = patch.device_label {
                let trimmed = label_raw.trim();
                let next = if trimmed.is_empty() {
                    None
                } else {
                    Some(trimmed.chars().take(128).collect::<String>())
                };
                if guard.device_label != next {
                    guard.device_label = next.clone();
                    if let Some(valid_label) = next {
                        label_to_sync = Some(valid_label);
                    }
                }
            }
            RemoteHostPersistedConfig {
                enabled: guard.enabled,
                bots_enabled: guard.bots_enabled,
                device_label: guard.device_label.clone(),
                installation_id: guard.installation_id.clone(),
            }
        };

        let data_dir = self.data_dir.clone();
        tokio::task::spawn_blocking(move || save_remote_host_config(&data_dir, &persisted))
            .await
            .context("remote host config save task panicked")??;

        if needs_reconnect {
            self.config_generation.fetch_add(1, Ordering::SeqCst);
        }
        drop(identity_guard);

        if let Some(new_label) = label_to_sync {
            let device_id = self.status.lock().unwrap().server_device_id.clone();
            if let (Some(dev_id), Some((creds, _))) =
                (device_id, self.active_credentials_with_source().await)
            {
                let base = creds.server_url.trim_end_matches('/').to_string();
                let token = creds.token.clone();
                tokio::spawn(async move {
                    if let Ok(client) = reqwest::Client::builder()
                        .timeout(Duration::from_secs(10))
                        .build()
                    {
                        let _ = client
                            .patch(format!("{base}/api/devices/{dev_id}"))
                            .bearer_auth(&token)
                            .json(&json!({ "name": new_label }))
                            .send()
                            .await;
                    }
                });
            }
        }

        if needs_reconnect {
            self.events.emit_ephemeral(
                "remote.config_changed",
                None,
                None,
                None,
                json!({ "source": "config_api" }),
            );
        }
        self.emit_status_changed();
        Ok(self.status())
    }

    pub async fn save_standalone_credentials(
        &self,
        mut creds: CloudSessionCredentials,
        e2ee_secret_key_b64: Option<String>,
    ) -> Result<RemoteHostStatus> {
        creds.server_url = crate::standalone_remote::normalize_server_url(&creds.server_url)?;
        if creds.token.trim().is_empty() {
            anyhow::bail!("token must not be empty");
        }
        let identity_guard = self.identity_lock.lock().await;
        if let Some(secret_b64) = e2ee_secret_key_b64 {
            let trimmed = secret_b64.trim();
            if !trimmed.is_empty() {
                let data_dir = self.data_dir.clone();
                let owned = trimmed.to_string();
                tokio::task::spawn_blocking(move || {
                    import_e2ee_keypair_if_different(&data_dir, &owned)
                })
                .await
                .context("keypair import task panicked")??;
                let data_dir_reload = self.data_dir.clone();
                if let Ok(Ok(kp)) =
                    tokio::task::spawn_blocking(move || load_or_create_e2ee_keypair(&data_dir_reload))
                        .await
                {
                    let mut guard = self.status.lock().unwrap();
                    guard.host_e2ee_public_key_b64 = Some(kp.public_key_b64());
                    guard.host_e2ee_fingerprint = Some(kp.short_fingerprint());
                }
            }
        }
        let data_dir = self.data_dir.clone();
        let creds_for_save = creds.clone();
        tokio::task::spawn_blocking(move || {
            crate::standalone_remote::save_credentials(&data_dir, &creds_for_save)
        })
        .await
        .context("standalone credential save task panicked")??;

        let effective_install = self.effective_installation_id(&creds);
        {
            let mut guard = self.status.lock().unwrap();
            guard.last_error = None;
            guard.server_url = Some(creds.server_url);
            guard.username = Some(creds.username);
            guard.credential_source = Some("standalone".to_string());
            guard.active_installation_id = Some(effective_install);
        }
        self.config_generation.fetch_add(1, Ordering::SeqCst);
        drop(identity_guard);
        self.events.emit_ephemeral(
            "remote.auth_changed",
            None,
            None,
            None,
            json!({ "source": "credentials_api" }),
        );
        self.emit_status_changed();
        Ok(self.status())
    }

    pub async fn clear_standalone_credentials(&self) -> Result<RemoteHostStatus> {
        let identity_guard = self.identity_lock.lock().await;
        let data_dir = self.data_dir.clone();
        tokio::task::spawn_blocking(move || crate::standalone_remote::clear_credentials(&data_dir))
            .await
            .context("standalone credential clear task panicked")??;
        {
            let mut guard = self.status.lock().unwrap();
            if guard.credential_source.as_deref() == Some("standalone") {
                guard.credential_source = None;
                guard.username = None;
                guard.server_url = None;
                guard.server_device_id = None;
                guard.active_installation_id = None;
                guard.last_error = None;
            }
        }
        self.config_generation.fetch_add(1, Ordering::SeqCst);
        drop(identity_guard);
        self.events.emit_ephemeral(
            "remote.auth_changed",
            None,
            None,
            None,
            json!({ "source": "credentials_cleared" }),
        );
        self.emit_status_changed();
        Ok(self.status())
    }

    pub async fn redacted_credentials_info(&self) -> Value {
        match self.active_credentials_with_source().await {
            Some((creds, source)) => json!({
                "configured": true,
                "source": source,
                "server_url": creds.server_url,
                "username": creds.username,
                "user_id": creds.user_id,
                "auth_session_id": creds.auth_session_id,
                "device_name": creds.device_name,
                "installation_id": self.effective_installation_id(&creds),
            }),
            None => json!({
                "configured": false,
                "source": Value::Null,
            }),
        }
    }

    pub fn start_background(self: &Arc<Self>) {
        if !self.status.lock().unwrap().enabled {
            info!("AdeckDaemon remote host starts paused (waiting for config enable)");
        }
        let mgr = Arc::clone(self);
        tokio::spawn(async move {
            mgr.supervisor_loop().await;
        });
    }

    async fn active_credentials_with_source(&self) -> Option<(CloudSessionCredentials, &'static str)> {
        if let Some(cloud_creds) = self.cloud.session_credentials() {
            return Some((cloud_creds, "cloud"));
        }
        let data_dir = self.data_dir.clone();
        tokio::task::spawn_blocking(move || crate::standalone_remote::load_credentials(&data_dir))
            .await
            .ok()
            .flatten()
            .map(|creds| (creds, "standalone"))
    }

    async fn supervisor_loop(self: Arc<Self>) {
        let mut backoff_secs = 1u64;
        let mut auth_rx = self.events.subscribe();

        loop {
            if !self.status.lock().unwrap().enabled {
                self.set_disconnected(None, None);
                let _ = tokio::time::timeout(Duration::from_secs(30), async {
                    while let Ok(ev) = auth_rx.recv().await {
                        if matches!(
                            ev.event_type.as_str(),
                            "remote.config_changed" | "cloud.auth_changed" | "remote.auth_changed"
                        ) {
                            break;
                        }
                    }
                })
                .await;
                backoff_secs = 1;
                continue;
            }

            let Some((creds, source)) = self.active_credentials_with_source().await else {
                {
                    let mut guard = self.status.lock().unwrap();
                    guard.credential_source = None;
                    guard.username = None;
                    guard.active_installation_id = None;
                }
                self.set_disconnected(None, None);
                // Wait for cloud/standalone auth event or periodic check.
                let _ = tokio::time::timeout(Duration::from_secs(5), async {
                    while let Ok(ev) = auth_rx.recv().await {
                        if matches!(
                            ev.event_type.as_str(),
                            "cloud.auth_changed" | "remote.auth_changed" | "remote.config_changed"
                        ) {
                            break;
                        }
                    }
                })
                .await;
                backoff_secs = 1;
                continue;
            };

            let run_start_gen = self.config_generation.load(Ordering::SeqCst);
            let active_install = self.effective_installation_id(&creds);
            {
                let mut guard = self.status.lock().unwrap();
                guard.credential_source = Some(source.to_string());
                guard.username = Some(creds.username.clone());
                guard.active_installation_id = Some(active_install);
            }

            match self.run_single_connection(creds, source).await {
                Ok(()) => {
                    backoff_secs = 1;
                    if self.config_generation.load(Ordering::SeqCst) != run_start_gen {
                        // Config or identity changed (e.g. macOS migration of installation_id/E2EE key);
                        // reconnect immediately without backoff delay.
                        continue;
                    }
                }
                Err(err) => {
                    let msg = err.to_string();
                    warn!(error = %msg, "AdeckDaemon remote host connection ended");
                    self.set_disconnected(None, Some(msg));
                    if self.config_generation.load(Ordering::SeqCst) != run_start_gen {
                        backoff_secs = 1;
                        continue;
                    }
                }
            }

            let delay = Duration::from_secs(backoff_secs.min(30));
            backoff_secs = (backoff_secs * 2).min(30);
            let _ = tokio::time::timeout(delay, async {
                while let Ok(ev) = auth_rx.recv().await {
                    if matches!(
                        ev.event_type.as_str(),
                        "cloud.auth_changed" | "remote.auth_changed" | "remote.config_changed"
                    ) {
                        break;
                    }
                }
            })
            .await;
        }
    }

    fn set_disconnected(&self, server_url: Option<String>, last_error: Option<String>) {
        let changed = {
            let mut guard = self.status.lock().unwrap();
            let was_connected = guard.connected;
            let prev_error = guard.last_error.clone();
            guard.connected = false;
            guard.server_url = server_url;
            guard.active_sessions = 0;
            guard.active_p2p_sessions = 0;
            if last_error.is_some() {
                guard.last_error = last_error;
            }
            was_connected || guard.last_error != prev_error
        };
        if changed {
            self.emit_status_changed();
        }
    }

    async fn register_device(
        &self,
        creds: &CloudSessionCredentials,
        installation_id: &str,
        host_keypair: &E2eeKeypair,
    ) -> Result<(String, Option<String>)> {
        let base = creds.server_url.trim_end_matches('/');
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(12))
            .build()?;
        let effective_name = self
            .status
            .lock()
            .unwrap()
            .device_label
            .clone()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| creds.device_name.clone());
        let mut payload = json!({
            "installation_id": installation_id,
            "name": effective_name,
            "e2ee_public_key": host_keypair.public_key_b64(),
        });
        let legacy_creds_installation_id = creds.resolved_installation_id();
        if legacy_creds_installation_id != installation_id {
            // Inform server that this unified host supersedes the older split daemon
            // installation_id from cloud.json so an offline duplicate row can be retired.
            payload["supersedes_installation_id"] = Value::String(legacy_creds_installation_id);
        }
        let resp = client
            .post(format!("{base}/api/devices/register"))
            .bearer_auth(&creds.token)
            .json(&payload)
            .send()
            .await
            .context("failed to register AdeckDaemon host device")?;
        if !resp.status().is_success() {
            let status = resp.status();
            let text = resp.text().await.unwrap_or_default();
            if status.as_u16() == 401 || status.as_u16() == 403 {
                anyhow::bail!("unauthorized: HTTP {status} {text}");
            }
            anyhow::bail!("device registration failed (HTTP {status}): {text}");
        }
        let body: Value = resp.json().await?;
        let id = body["data"]["id"]
            .as_str()
            .map(ToString::to_string)
            .context("device registration missing data.id")?;
        let returned_name = body["data"]["name"]
            .as_str()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        Ok((id, returned_name))
    }

    async fn run_single_connection(
        self: &Arc<Self>,
        creds: CloudSessionCredentials,
        credential_source: &'static str,
    ) -> Result<()> {
        // Subscribe BEFORE loading identity or starting network handshakes so a
        // concurrent `/v1/remote-host/config` update during startup is never dropped.
        let mut auth_events = self.events.subscribe();
        let (start_gen, installation_id, host_keypair) = {
            let _identity_guard = self.identity_lock.lock().await;
            let config_gen = self.config_generation.load(Ordering::SeqCst);
            let data_dir = self.data_dir.clone();
            let keypair = tokio::task::spawn_blocking(move || load_or_create_e2ee_keypair(&data_dir))
                .await
                .context("keypair load task panicked")??;
            let install_id = self.effective_installation_id(&creds);
            (config_gen, install_id, Arc::new(keypair))
        };

        if self.config_generation.load(Ordering::SeqCst) != start_gen
            || !self.status.lock().unwrap().enabled
        {
            return Ok(());
        }

        let (device_id, registered_name) = tokio::select! {
            biased;
            _ = wait_for_config_or_auth_change(&mut auth_events, &self.config_generation, start_gen) => {
                info!("aborting in-flight device registration after remote host config/auth update");
                return Ok(());
            }
            reg = self.register_device(&creds, &installation_id, &host_keypair) => {
                match reg {
                    Ok(pair) => pair,
                    Err(err) => {
                        if err.to_string().starts_with("unauthorized:") {
                            self.handle_auth_revoked("unauthorized", credential_source)
                                .await;
                        }
                        return Err(err);
                    }
                }
            }
        };

        if self.config_generation.load(Ordering::SeqCst) != start_gen
            || !self.status.lock().unwrap().enabled
        {
            info!("restarting remote host connection after concurrent config/auth update");
            return Ok(());
        }

        let ws_url = http_to_ws_url(&creds.server_url, "/api/ws/desktop")?;
        let mut request = ws_url.into_client_request()?;
        request.headers_mut().insert(
            "Authorization",
            HeaderValue::from_str(&format!("Bearer {}", creds.token))?,
        );

        let (ws_stream, _) = tokio::select! {
            biased;
            _ = wait_for_config_or_auth_change(&mut auth_events, &self.config_generation, start_gen) => {
                info!("aborting in-flight host WebSocket connect after remote host config/auth update");
                return Ok(());
            }
            conn = connect_async(request) => {
                conn.context("failed to connect to Adeck Server host WebSocket")?
            }
        };

        if self.config_generation.load(Ordering::SeqCst) != start_gen
            || !self.status.lock().unwrap().enabled
        {
            info!("closing stale host WebSocket after concurrent config/auth update");
            return Ok(());
        }

        let (mut ws_tx, mut ws_rx) = ws_stream.split();
        let (out_tx, mut out_rx) = mpsc::channel::<Value>(256);

        // Writer task draining outbound signaling/snapshot/command replies.
        let writer = tokio::spawn(async move {
            while let Some(msg) = out_rx.recv().await {
                let Ok(text) = serde_json::to_string(&msg) else {
                    continue;
                };
                if ws_tx.send(WsMessage::Text(text.into())).await.is_err() {
                    break;
                }
            }
        });

        let capabilities = self.advertised_capabilities();
        // Send canonical hello frame with host static X25519 public key.
        out_tx
            .send(json!({
                "type": "hello",
                "device_id": device_id,
                "host_public_key_b64": host_keypair.public_key_b64(),
                "capabilities": capabilities,
            }))
            .await?;

        {
            let mut guard = self.status.lock().unwrap();
            if self.config_generation.load(Ordering::SeqCst) != start_gen || !guard.enabled {
                drop(guard);
                drop(out_tx);
                writer.abort();
                return Ok(());
            }
            guard.connected = true;
            guard.server_url = Some(creds.server_url.clone());
            guard.server_device_id = Some(device_id.clone());
            guard.active_installation_id = Some(installation_id.clone());
            if let Some(name) = registered_name {
                guard.device_label = Some(name);
            } else if guard.device_label.is_none() {
                guard.device_label = Some(creds.device_name.clone());
            }
            guard.host_e2ee_public_key_b64 = Some(host_keypair.public_key_b64());
            guard.host_e2ee_fingerprint = Some(host_keypair.short_fingerprint());
            guard.last_error = None;
        }
        self.emit_status_changed();
        info!(device_id = %device_id, installation_id = %installation_id, server = %creds.server_url, "AdeckDaemon remote host connected; awaiting host key proof");

        let mut provider_updates = self.providers.subscribe();
        let mut ping_interval = tokio::time::interval(Duration::from_secs(5));
        ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

        let sessions: Arc<Mutex<HashMap<String, mpsc::Sender<SessionControl>>>> =
            Arc::new(Mutex::new(HashMap::new()));
        let mut welcomed = false;

        let result: Result<()> = loop {
            tokio::select! {
                _ = ping_interval.tick() => {
                    if out_tx.send(json!({"type": "ping"})).await.is_err() {
                        break Ok(());
                    }
                }
                ev = provider_updates.recv() => {
                    if !welcomed {
                        continue;
                    }
                    match ev {
                        Ok(ProviderUpdateEvent::TerminalsChanged) => {
                            self.publish_terminals(&out_tx).await;
                        }
                        Ok(ProviderUpdateEvent::AgentsChanged) => {
                            self.publish_agents(&out_tx).await;
                        }
                        Ok(ProviderUpdateEvent::ProvidersChanged) => {
                            self.publish_terminals(&out_tx).await;
                            self.publish_agents(&out_tx).await;
                        }
                        Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                            self.publish_terminals(&out_tx).await;
                            self.publish_agents(&out_tx).await;
                        }
                        Err(_) => {}
                    }
                }
                _ = wait_for_config_or_auth_change(&mut auth_events, &self.config_generation, start_gen) => {
                    // Reconnect using refreshed credentials/identity/capabilities or disconnect when disabled.
                    break Ok(());
                }
                incoming = ws_rx.next() => {
                    let Some(frame) = incoming else {
                        break Ok(());
                    };
                    match frame {
                        Ok(WsMessage::Text(text)) => {
                            let Ok(msg) = serde_json::from_str::<Value>(&text) else {
                                continue;
                            };
                            if !self.handle_server_message(
                                msg,
                                &out_tx,
                                &sessions,
                                &creds,
                                credential_source,
                                &device_id,
                                &host_keypair,
                                &mut welcomed,
                            ).await {
                                break Ok(());
                            }
                        }
                        Ok(WsMessage::Close(_)) => break Ok(()),
                        Err(err) => break Err(err.into()),
                        _ => {}
                    }
                }
            }
        };

        // Tear down all active P2P/relay sessions cleanly.
        let active: Vec<_> = sessions.lock().unwrap().drain().map(|(_, tx)| tx).collect();
        for tx in active {
            let _ = tx.try_send(SessionControl::Detach);
        }
        self.set_disconnected(Some(creds.server_url), None);
        drop(out_tx);
        writer.abort();
        result
    }

    async fn handle_auth_revoked(&self, code: &str, credential_source: &'static str) {
        if credential_source == "standalone" {
            let data_dir = self.data_dir.clone();
            let _ = tokio::task::spawn_blocking(move || {
                crate::standalone_remote::clear_credentials(&data_dir)
            })
            .await;
        }
        {
            let mut guard = self.status.lock().unwrap();
            guard.last_error = Some(code.to_string());
        }
        self.events.emit_ephemeral(
            "remote_host.auth_revoked",
            None,
            None,
            None,
            json!({
                "code": code,
                "credential_source": credential_source,
            }),
        );
        self.emit_status_changed();
    }

    async fn publish_terminals(&self, out_tx: &mpsc::Sender<Value>) {
        let items = self.providers.aggregated_terminals();
        let _ = out_tx
            .send(json!({
                "type": "terminals",
                "items": items,
            }))
            .await;
    }

    async fn publish_agents(&self, _out_tx: &mpsc::Sender<Value>) {
        // Agent snapshots contain prompts and assistant replies; deliver them exclusively
        // over end-to-end encrypted device sessions (`topic: "agents"` / `agents.snapshot`)
        // rather than pushing plaintext over the control WebSocket.
    }

    /// Returns `false` when the host connection should terminate (e.g. session revoked).
    #[allow(clippy::too_many_arguments)]
    async fn handle_server_message(
        self: &Arc<Self>,
        msg: Value,
        out_tx: &mpsc::Sender<Value>,
        sessions: &Arc<Mutex<HashMap<String, mpsc::Sender<SessionControl>>>>,
        creds: &CloudSessionCredentials,
        credential_source: &'static str,
        device_id: &str,
        host_keypair: &Arc<E2eeKeypair>,
        welcomed: &mut bool,
    ) -> bool {
        let Some(kind) = msg.get("type").and_then(Value::as_str) else {
            return true;
        };
        match kind {
            "host_challenge" => {
                match serde_json::from_value::<HostChallengeMessage>(msg)
                    .and_then(|c| Ok(solve_host_challenge(host_keypair, &c)))
                {
                    Ok(Ok(ack)) => {
                        if let Ok(val) = serde_json::to_value(&ack) {
                            let _ = out_tx.send(val).await;
                        }
                    }
                    Ok(Err(err)) => {
                        warn!(error = %err, "failed to solve host proof challenge");
                        return false;
                    }
                    Err(err) => {
                        warn!(error = %err, "malformed host_challenge from server");
                        return false;
                    }
                }
            }
            "welcome" => {
                *welcomed = true;
                info!(device_id = %device_id, "AdeckDaemon remote host authenticated (welcome)");
                self.publish_terminals(out_tx).await;
                self.publish_agents(out_tx).await;
            }
            "device_updated" => {
                let updated_name = msg
                    .get("device")
                    .and_then(|d| d.get("name"))
                    .or_else(|| msg.get("name"))
                    .and_then(Value::as_str)
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
                if let Some(name) = updated_name {
                    let persisted = {
                        let mut guard = self.status.lock().unwrap();
                        guard.device_label = Some(name);
                        RemoteHostPersistedConfig {
                            enabled: guard.enabled,
                            bots_enabled: guard.bots_enabled,
                            device_label: guard.device_label.clone(),
                            installation_id: guard.installation_id.clone(),
                        }
                    };
                    let data_dir = self.data_dir.clone();
                    tokio::spawn(async move {
                        let _ = tokio::task::spawn_blocking(move || {
                            save_remote_host_config(&data_dir, &persisted)
                        })
                        .await;
                    });
                    self.emit_status_changed();
                }
            }
            "pong" => {}
            "error" => {
                let code = msg.get("code").and_then(Value::as_str).unwrap_or("error");
                warn!(code = %code, "server reported error on AdeckDaemon host socket");
                if matches!(code, "session_revoked" | "account_disabled" | "unauthorized") {
                    self.handle_auth_revoked(code, credential_source).await;
                    return false;
                }
                if matches!(code, "host_proof_failed" | "host_key_mismatch") {
                    self.status.lock().unwrap().last_error = Some(code.to_string());
                    self.emit_status_changed();
                    return false;
                }
            }
            "command" => {
                let providers = Arc::clone(&self.providers);
                let out = out_tx.clone();
                tokio::spawn(async move {
                    let Some(request_id) = msg.get("request_id").and_then(Value::as_str) else {
                        return;
                    };
                    let operation_id = msg
                        .get("operation_id")
                        .and_then(Value::as_str)
                        .unwrap_or("");
                    let operation = msg.get("operation").and_then(Value::as_str).unwrap_or("");
                    let terminal_id = msg.get("terminal_id").and_then(Value::as_str);
                    let mut reply = providers
                        .forward_terminal_command(operation, operation_id, terminal_id, None)
                        .await;
                    if let Some(obj) = reply.as_object_mut() {
                        obj.insert("type".into(), Value::String("command_result".into()));
                        obj.insert("request_id".into(), Value::String(request_id.into()));
                    }
                    let _ = out.send(reply).await;
                });
            }
            "agent_command" => {
                let providers = Arc::clone(&self.providers);
                let out = out_tx.clone();
                tokio::spawn(async move {
                    let Some(request_id) = msg.get("request_id").and_then(Value::as_str) else {
                        return;
                    };
                    let operation_id = msg
                        .get("operation_id")
                        .and_then(Value::as_str)
                        .unwrap_or("");
                    let action = msg.get("action").and_then(Value::as_str).unwrap_or("");
                    let payload = msg.get("payload").cloned().unwrap_or_else(|| json!({}));
                    let mut reply = providers
                        .forward_agent_action(operation_id, action, payload, None)
                        .await;
                    if let Some(obj) = reply.as_object_mut() {
                        obj.insert("type".into(), Value::String("agent_command_result".into()));
                        obj.insert("request_id".into(), Value::String(request_id.into()));
                    }
                    let _ = out.send(reply).await;
                });
            }
            "agent_detail_command" => {
                let providers = Arc::clone(&self.providers);
                let agent_core = Arc::clone(&self.agent_core);
                let data_dir = self.data_dir.clone();
                let out = out_tx.clone();
                tokio::spawn(async move {
                    let Some(command_id) = msg
                        .get("command_id")
                        .and_then(Value::as_str)
                        .map(ToString::to_string)
                    else {
                        return;
                    };
                    let mut reply = resolve_agent_detail_packet(
                        &providers,
                        &agent_core,
                        &data_dir,
                        &msg,
                        None,
                        false,
                    )
                    .await;
                    if let Some(obj) = reply.as_object_mut() {
                        obj.insert("type".into(), Value::String("agent_detail_result".into()));
                        obj.insert("command_id".into(), Value::String(command_id));
                    }
                    let _ = out.send(reply).await;
                });
            }
            "agent_sessions_command"
            | "directory_command"
            | "file_list_command"
            | "file_stat_command"
            | "file_chunk_command" => {
                let providers = Arc::clone(&self.providers);
                let store = Arc::clone(&self.store);
                let data_dir = self.data_dir.clone();
                let out = out_tx.clone();
                let kind_owned = kind.to_string();
                tokio::spawn(async move {
                    let Some(command_id) = msg
                        .get("command_id")
                        .and_then(Value::as_str)
                        .map(ToString::to_string)
                    else {
                        return;
                    };
                    let capability = if kind_owned.starts_with("agent_") {
                        "agents"
                    } else {
                        "files"
                    };
                    let session_hint = msg
                        .get("session_id")
                        .and_then(Value::as_str)
                        .map(ToString::to_string);
                    let terminal_hint = msg
                        .get("terminal_id")
                        .and_then(Value::as_str)
                        .map(ToString::to_string);
                    let result_type = kind_owned.replace("_command", "_result");
                    let packet_map = msg.as_object().cloned().unwrap_or_default();
                    let requested_cwd = packet_map
                        .get("cwd")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    let mut reply = if kind_owned == "agent_sessions_command" {
                        let home_dir = PathBuf::from(std::env::var("HOME").unwrap_or_default());
                        let exclusion = crate::agent_api::BotExecutionExclusionFilter::from_store(
                            &store, &data_dir, &home_dir,
                        );
                        if exclusion.is_managed_bot_path(&requested_cwd) {
                            json!({"ok": true, "sessions": []})
                        } else {
                            let mut fwd = providers
                                .forward_command_packet(
                                    capability,
                                    packet_map,
                                    None,
                                    session_hint.as_deref(),
                                    terminal_hint.as_deref(),
                                )
                                .await;
                            if let Some(arr) = fwd.get_mut("sessions").and_then(Value::as_array_mut) {
                                arr.retain(|entry| {
                                    let sid = entry.get("id").and_then(Value::as_str).unwrap_or("");
                                    let title =
                                        entry.get("title").and_then(Value::as_str).unwrap_or("");
                                    !exclusion.matches(sid, &requested_cwd, "", title)
                                });
                            }
                            fwd
                        }
                    } else if capability == "files"
                        && providers
                            .resolve_provider_for_capability("files", None)
                            .is_none()
                    {
                        let kind_for_local = kind_owned.clone();
                        let params_for_local = Value::Object(packet_map);
                        tokio::task::spawn_blocking(move || {
                            crate::remote_files::handle_local_file_command(
                                &kind_for_local,
                                &params_for_local,
                            )
                        })
                        .await
                        .unwrap_or_else(|_| json!({"ok": false, "error": "internal_error"}))
                    } else {
                        providers
                            .forward_command_packet(
                                capability,
                                packet_map,
                                None,
                                session_hint.as_deref(),
                                terminal_hint.as_deref(),
                            )
                            .await
                    };
                    if let Some(obj) = reply.as_object_mut() {
                        obj.insert("type".into(), Value::String(result_type));
                        obj.insert("command_id".into(), Value::String(command_id));
                    }
                    let _ = out.send(reply).await;
                });
            }
            "attach" => {
                let Some(cid) = msg
                    .get("connection_id")
                    .and_then(Value::as_str)
                    .map(ToString::to_string)
                else {
                    return true;
                };
                let Some(terminal_id) = msg
                    .get("terminal_id")
                    .and_then(Value::as_str)
                    .map(ToString::to_string)
                else {
                    return true;
                };
                let mode = msg
                    .get("mode")
                    .and_then(Value::as_str)
                    .unwrap_or("auto")
                    .to_string();
                let ice_servers = extract_ice_servers(&msg);
                self.spawn_terminal_session(
                    cid,
                    device_id.to_string(),
                    terminal_id,
                    mode,
                    ice_servers,
                    creds.server_url.clone(),
                    creds.token.clone(),
                    Arc::clone(host_keypair),
                    out_tx.clone(),
                    Arc::clone(sessions),
                );
            }
            "device_attach" => {
                let Some(cid) = msg
                    .get("connection_id")
                    .and_then(Value::as_str)
                    .map(ToString::to_string)
                else {
                    return true;
                };
                let mode = msg
                    .get("mode")
                    .and_then(Value::as_str)
                    .unwrap_or("auto")
                    .to_string();
                let ice_servers = extract_ice_servers(&msg);
                self.spawn_device_session(
                    cid,
                    device_id.to_string(),
                    mode,
                    ice_servers,
                    creds.server_url.clone(),
                    creds.token.clone(),
                    Arc::clone(host_keypair),
                    out_tx.clone(),
                    Arc::clone(sessions),
                );
            }
            "file_attach" => {
                let Some(cid) = msg
                    .get("connection_id")
                    .and_then(Value::as_str)
                    .map(ToString::to_string)
                else {
                    return true;
                };
                let mode = msg
                    .get("mode")
                    .and_then(Value::as_str)
                    .unwrap_or("auto")
                    .to_string();
                let ice_servers = extract_ice_servers(&msg);
                self.spawn_file_session(
                    cid,
                    device_id.to_string(),
                    mode,
                    ice_servers,
                    creds.server_url.clone(),
                    creds.token.clone(),
                    Arc::clone(host_keypair),
                    out_tx.clone(),
                    Arc::clone(sessions),
                );
            }
            "signal" => {
                if let (Some(cid), Some(sig)) = (
                    msg.get("connection_id").and_then(Value::as_str),
                    msg.get("signal").cloned(),
                ) && let Some(tx) = sessions.lock().unwrap().get(cid).cloned()
                {
                    let _ = tx.try_send(SessionControl::Signal(sig));
                }
            }
            "relay_open" => {
                if let (Some(cid), Some(relay_path), Some(ticket)) = (
                    msg.get("connection_id").and_then(Value::as_str),
                    msg.get("relay_path").and_then(Value::as_str),
                    msg.get("ticket").and_then(Value::as_str),
                ) && let Some(tx) = sessions.lock().unwrap().get(cid).cloned()
                {
                    let early_e2ee_hello = msg
                        .get("e2ee_hello")
                        .and_then(Value::as_str)
                        .map(ToString::to_string);
                    let _ = tx.try_send(SessionControl::OpenSplice {
                        relay_path: relay_path.to_string(),
                        ticket: ticket.to_string(),
                        early_e2ee_hello,
                    });
                }
            }
            "detached" => {
                if let Some(cid) = msg.get("connection_id").and_then(Value::as_str)
                    && let Some(tx) = sessions.lock().unwrap().remove(cid)
                {
                    let _ = tx.try_send(SessionControl::Detach);
                }
            }
            other => {
                debug!(kind = %other, "ignoring unhandled Server host message");
            }
        }
        true
    }

    #[allow(clippy::too_many_arguments)]
    fn spawn_terminal_session(
        self: &Arc<Self>,
        connection_id: String,
        device_id: String,
        terminal_id: String,
        mode: String,
        ice_servers: Vec<String>,
        server_url: String,
        token: String,
        host_keypair: Arc<E2eeKeypair>,
        ws_out: mpsc::Sender<Value>,
        sessions: Arc<Mutex<HashMap<String, mpsc::Sender<SessionControl>>>>,
    ) {
        let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<SessionControl>(128);
        sessions
            .lock()
            .unwrap()
            .insert(connection_id.clone(), ctrl_tx);
        self.bump_sessions(1, 0);

        let mgr = Arc::clone(self);
        tokio::spawn(async move {
            let (term_tx, mut term_rx) = mpsc::channel::<Value>(256);
            if mgr
                .providers
                .attach_terminal_stream(connection_id.clone(), terminal_id.clone(), term_tx, None)
                .await
                .is_err()
            {
                let _ = ws_out
                    .send(json!({
                        "type": "detached",
                        "connection_id": connection_id,
                        "reason": "terminal_ended",
                    }))
                    .await;
                sessions.lock().unwrap().remove(&connection_id);
                mgr.bump_sessions(-1, 0);
                return;
            }

            let (peer_tx, mut peer_rx) = mpsc::channel::<PeerEvent>(128);
            let mut peer = if mode == "auto" {
                RemoteWebRtcPeer::new_answerer(
                    ice_servers,
                    device_id.clone(),
                    connection_id.clone(),
                    Arc::clone(&host_keypair),
                    peer_tx.clone(),
                )
                .await
                .ok()
            } else {
                None
            };
            let mut p2p_open = false;
            let (splice_ev_tx, mut splice_ev_rx) = mpsc::channel::<SpliceEvent>(256);
            let mut splice_out_tx: Option<mpsc::Sender<SpliceOutbound>> = None;
            let mut splice_ready = false;
            let mut establish_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(45));

            loop {
                let establish_sleep = async {
                    if let Some(dl) = establish_deadline {
                        tokio::time::sleep_until(dl).await;
                    } else {
                        std::future::pending::<()>().await;
                    }
                };
                tokio::select! {
                    _ = establish_sleep => {
                        debug!(connection_id = %connection_id, "terminal remote session handshake timed out; reclaiming peer");
                        break;
                    }
                    Some(ctrl) = ctrl_rx.recv() => {
                        match ctrl {
                            SessionControl::Signal(sig) => {
                                if splice_out_tx.is_none() && let Some(ref p) = peer {
                                    let _ = p.handle_signal(&sig, &peer_tx).await;
                                }
                            }
                            SessionControl::OpenSplice { relay_path, ticket, early_e2ee_hello } => {
                                if let Some(p) = peer.take() {
                                    p.close().await;
                                }
                                if p2p_open {
                                    p2p_open = false;
                                    mgr.bump_sessions(0, -1);
                                }
                                splice_ready = false;
                                establish_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(30));
                                splice_out_tx = Some(spawn_e2ee_splice_host(
                                    server_url.clone(),
                                    relay_path,
                                    token.clone(),
                                    device_id.clone(),
                                    connection_id.clone(),
                                    ticket,
                                    early_e2ee_hello,
                                    Arc::clone(&host_keypair),
                                    splice_ev_tx.clone(),
                                ));
                            }
                            SessionControl::Detach => break,
                        }
                    }
                    Some(sev) = splice_ev_rx.recv() => {
                        match sev {
                            SpliceEvent::Ready => {
                                splice_ready = true;
                                establish_deadline = None;
                            }
                            SpliceEvent::Message(payload) => {
                                if splice_ready {
                                    let _ = mgr.providers.forward_terminal_input(&connection_id, payload).await;
                                }
                            }
                            SpliceEvent::Binary(_) => {}
                            SpliceEvent::Closed(reason) => {
                                debug!(connection_id = %connection_id, reason = %reason, "terminal E2EE splice closed");
                                break;
                            }
                        }
                    }
                    Some(ev) = peer_rx.recv() => {
                        match ev {
                            PeerEvent::Signal(sig) => {
                                let _ = ws_out.send(json!({
                                    "type": "signal",
                                    "connection_id": connection_id,
                                    "signal": sig,
                                })).await;
                            }
                            PeerEvent::Open => {
                                if splice_out_tx.is_none() && !p2p_open {
                                    p2p_open = true;
                                    establish_deadline = None;
                                    mgr.bump_sessions(0, 1);
                                }
                            }
                            PeerEvent::Message(payload) => {
                                if p2p_open {
                                    let _ = mgr.providers.forward_terminal_input(&connection_id, payload).await;
                                }
                            }
                            PeerEvent::Binary(_) => {}
                            PeerEvent::Failure(reason) => {
                                debug!(connection_id = %connection_id, reason = %reason, "terminal P2P peer ended");
                                if let Some(p) = peer.take() {
                                    p.close().await;
                                }
                                let was_open = p2p_open;
                                if p2p_open {
                                    p2p_open = false;
                                    mgr.bump_sessions(0, -1);
                                }
                                if was_open && splice_out_tx.is_none() {
                                    let _ = ws_out.send(json!({
                                        "type": "detached",
                                        "connection_id": connection_id,
                                        "reason": "p2p_closed",
                                    })).await;
                                    break;
                                } else if splice_out_tx.is_none() {
                                    // Bound waiting time for a client relay_open fallback after pre-open ICE failure.
                                    establish_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(15));
                                }
                            }
                        }
                    }
                    Some(frame) = term_rx.recv() => {
                        if p2p_open && let Some(ref p) = peer {
                            let _ = p.send_json(&frame).await;
                        } else if splice_ready && let Some(ref tx) = splice_out_tx {
                            let _ = tx.try_send(SpliceOutbound::Json(frame));
                        }
                    }
                    else => break,
                }
            }

            drop(splice_out_tx);
            if let Some(p) = peer.take() {
                p.close().await;
            }
            mgr.providers.detach_terminal_stream(&connection_id).await;
            sessions.lock().unwrap().remove(&connection_id);
            mgr.bump_sessions(-1, if p2p_open { -1 } else { 0 });
        });
    }

    /// Binary E2EE file transfer session (`file_attach`) over P2P DataChannel
    /// or dedicated opaque E2EE Splice WebSocket.
    #[allow(clippy::too_many_arguments)]
    fn spawn_file_session(
        self: &Arc<Self>,
        connection_id: String,
        device_id: String,
        mode: String,
        ice_servers: Vec<String>,
        server_url: String,
        token: String,
        host_keypair: Arc<E2eeKeypair>,
        ws_out: mpsc::Sender<Value>,
        sessions: Arc<Mutex<HashMap<String, mpsc::Sender<SessionControl>>>>,
    ) {
        let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<SessionControl>(128);
        sessions
            .lock()
            .unwrap()
            .insert(connection_id.clone(), ctrl_tx);
        self.bump_sessions(1, 0);

        let mgr = Arc::clone(self);
        tokio::spawn(async move {
            let (peer_tx, mut peer_rx) = mpsc::channel::<PeerEvent>(128);
            let mut peer = if mode == "auto" {
                RemoteWebRtcPeer::new_answerer(
                    ice_servers,
                    device_id.clone(),
                    connection_id.clone(),
                    Arc::clone(&host_keypair),
                    peer_tx.clone(),
                )
                .await
                .ok()
            } else {
                None
            };
            let mut p2p_open = false;
            let (splice_ev_tx, mut splice_ev_rx) = mpsc::channel::<SpliceEvent>(256);
            let mut splice_out_tx: Option<mpsc::Sender<SpliceOutbound>> = None;
            let mut splice_ready = false;

            let cancel_gen = Arc::new(AtomicU64::new(0));
            let (chunk_tx, mut chunk_rx) = mpsc::channel::<(u64, SpliceOutbound)>(64);
            let uploads = Arc::new(Mutex::new(
                crate::remote_files::RemoteAttachmentUploadManager::new(
                    crate::remote_files::remote_attachments_root_dir(&mgr.data_dir),
                ),
            ));

            let dispatch_file_request = |payload: Value,
                                         cancel_gen: &Arc<AtomicU64>,
                                         chunk_tx: &mpsc::Sender<(u64, SpliceOutbound)>,
                                         uploads: &Arc<
                                             Mutex<
                                                 crate::remote_files::RemoteAttachmentUploadManager,
                                             >,
                                         >| {
                let kind = payload.get("type").and_then(Value::as_str).unwrap_or("");
                match kind {
                    "cancel_reads" => {
                        cancel_gen.fetch_add(1, Ordering::SeqCst);
                    }
                    "read_chunk" => {
                        let req_id = payload.get("req_id").and_then(Value::as_i64).unwrap_or(0);
                        let generation = cancel_gen.load(Ordering::SeqCst);
                        let gen_ref = Arc::clone(cancel_gen);
                        let tx = chunk_tx.clone();
                        tokio::spawn(async move {
                            let res = tokio::task::spawn_blocking(move || {
                                crate::remote_files::read_file_chunk_binary(&payload, req_id)
                                    .and_then(|chunk| chunk.encode_frame())
                            })
                            .await;
                            if gen_ref.load(Ordering::SeqCst) != generation {
                                return;
                            }
                            let outbound = match res {
                                Ok(Ok(frame)) => SpliceOutbound::Binary(frame),
                                Ok(Err(code)) => SpliceOutbound::Json(json!({
                                    "type": "chunk_error",
                                    "req_id": req_id,
                                    "error": code,
                                })),
                                Err(_) => SpliceOutbound::Json(json!({
                                    "type": "chunk_error",
                                    "req_id": req_id,
                                    "error": "internal_error",
                                })),
                            };
                            let _ = tx.send((generation, outbound)).await;
                        });
                    }
                    "upload_begin" => {
                        let reply = uploads
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .begin_upload(&payload);
                        let generation = cancel_gen.load(Ordering::SeqCst);
                        let _ = chunk_tx.try_send((generation, SpliceOutbound::Json(reply)));
                    }
                    "upload_finish" => {
                        let reply = uploads
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .finish_upload(&payload, MAX_REMOTE_ATTACHMENTS_TOTAL_BYTES);
                        let generation = cancel_gen.load(Ordering::SeqCst);
                        let _ = chunk_tx.try_send((generation, SpliceOutbound::Json(reply)));
                    }
                    "upload_abort" => {
                        uploads
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .abort_upload(&payload);
                    }
                    _ => {}
                }
            };

            let dispatch_file_binary = |bytes: Vec<u8>,
                                        cancel_gen: &Arc<AtomicU64>,
                                        chunk_tx: &mpsc::Sender<(u64, SpliceOutbound)>,
                                        uploads: &Arc<
                                            Mutex<
                                                crate::remote_files::RemoteAttachmentUploadManager,
                                            >,
                                        >| {
                let reply = uploads
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .write_chunk_frame(&bytes);
                let generation = cancel_gen.load(Ordering::SeqCst);
                let _ = chunk_tx.try_send((generation, SpliceOutbound::Json(reply)));
            };

            let mut establish_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(45));

            loop {
                let establish_sleep = async {
                    if let Some(dl) = establish_deadline {
                        tokio::time::sleep_until(dl).await;
                    } else {
                        std::future::pending::<()>().await;
                    }
                };
                tokio::select! {
                    _ = establish_sleep => {
                        debug!(connection_id = %connection_id, "file remote session handshake timed out; reclaiming peer");
                        break;
                    }
                    Some(ctrl) = ctrl_rx.recv() => {
                        match ctrl {
                            SessionControl::Signal(sig) => {
                                if splice_out_tx.is_none() && let Some(ref p) = peer {
                                    let _ = p.handle_signal(&sig, &peer_tx).await;
                                }
                            }
                            SessionControl::OpenSplice { relay_path, ticket, early_e2ee_hello } => {
                                if let Some(p) = peer.take() {
                                    p.close().await;
                                }
                                if p2p_open {
                                    p2p_open = false;
                                    mgr.bump_sessions(0, -1);
                                }
                                splice_ready = false;
                                establish_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(30));
                                splice_out_tx = Some(spawn_e2ee_splice_host(
                                    server_url.clone(),
                                    relay_path,
                                    token.clone(),
                                    device_id.clone(),
                                    connection_id.clone(),
                                    ticket,
                                    early_e2ee_hello,
                                    Arc::clone(&host_keypair),
                                    splice_ev_tx.clone(),
                                ));
                            }
                            SessionControl::Detach => break,
                        }
                    }
                    Some(sev) = splice_ev_rx.recv() => {
                        match sev {
                            SpliceEvent::Ready => {
                                splice_ready = true;
                                establish_deadline = None;
                            }
                            SpliceEvent::Message(payload) => {
                                if splice_ready {
                                    dispatch_file_request(payload, &cancel_gen, &chunk_tx, &uploads);
                                }
                            }
                            SpliceEvent::Binary(bytes) => {
                                if splice_ready {
                                    dispatch_file_binary(bytes, &cancel_gen, &chunk_tx, &uploads);
                                }
                            }
                            SpliceEvent::Closed(reason) => {
                                debug!(connection_id = %connection_id, reason = %reason, "file E2EE splice closed");
                                break;
                            }
                        }
                    }
                    Some(ev) = peer_rx.recv() => {
                        match ev {
                            PeerEvent::Signal(sig) => {
                                let _ = ws_out.send(json!({
                                    "type": "signal",
                                    "connection_id": connection_id,
                                    "signal": sig,
                                })).await;
                            }
                            PeerEvent::Open => {
                                if splice_out_tx.is_none() && !p2p_open {
                                    p2p_open = true;
                                    establish_deadline = None;
                                    mgr.bump_sessions(0, 1);
                                }
                            }
                            PeerEvent::Message(payload) => {
                                if p2p_open {
                                    dispatch_file_request(payload, &cancel_gen, &chunk_tx, &uploads);
                                }
                            }
                            PeerEvent::Binary(bytes) => {
                                if p2p_open {
                                    dispatch_file_binary(bytes, &cancel_gen, &chunk_tx, &uploads);
                                }
                            }
                            PeerEvent::Failure(reason) => {
                                debug!(connection_id = %connection_id, reason = %reason, "file P2P peer closed");
                                if let Some(p) = peer.take() {
                                    p.close().await;
                                }
                                let was_open = p2p_open;
                                if p2p_open {
                                    p2p_open = false;
                                    mgr.bump_sessions(0, -1);
                                }
                                if was_open && splice_out_tx.is_none() {
                                    let _ = ws_out.send(json!({
                                        "type": "detached",
                                        "connection_id": connection_id,
                                        "reason": "p2p_closed",
                                    })).await;
                                    break;
                                } else if splice_out_tx.is_none() {
                                    establish_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(15));
                                }
                            }
                        }
                    }
                    Some((generation, outbound)) = chunk_rx.recv() => {
                        if cancel_gen.load(Ordering::SeqCst) != generation {
                            continue;
                        }
                        if p2p_open && let Some(ref p) = peer {
                            match outbound {
                                SpliceOutbound::Binary(bytes) => {
                                    let _ = p.send_binary(&bytes).await;
                                }
                                SpliceOutbound::Json(val) => {
                                    let _ = p.send_json(&val).await;
                                }
                            }
                        } else if splice_ready && let Some(ref tx) = splice_out_tx {
                            let _ = tx.try_send(outbound);
                        }
                    }
                    else => break,
                }
            }

            cancel_gen.fetch_add(1, Ordering::SeqCst);
            drop(splice_out_tx);
            if let Some(p) = peer.take() {
                p.close().await;
            }
            sessions.lock().unwrap().remove(&connection_id);
            mgr.bump_sessions(-1, if p2p_open { -1 } else { 0 });
        });
    }

    /// Unified device-level P2P (or dedicated E2EE splice) session multiplexing RPCs,
    /// live Bot/Agent/Terminal event subscriptions, and interactive terminal streams.
    #[allow(clippy::too_many_arguments)]
    fn spawn_device_session(
        self: &Arc<Self>,
        connection_id: String,
        device_id: String,
        mode: String,
        ice_servers: Vec<String>,
        server_url: String,
        token: String,
        host_keypair: Arc<E2eeKeypair>,
        ws_out: mpsc::Sender<Value>,
        sessions: Arc<Mutex<HashMap<String, mpsc::Sender<SessionControl>>>>,
    ) {
        let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<SessionControl>(128);
        sessions
            .lock()
            .unwrap()
            .insert(connection_id.clone(), ctrl_tx);
        self.bump_sessions(1, 0);

        let mgr = Arc::clone(self);
        tokio::spawn(async move {
            let (peer_tx, mut peer_rx) = mpsc::channel::<PeerEvent>(128);
            let mut peer = if mode == "auto" {
                RemoteWebRtcPeer::new_answerer(
                    ice_servers,
                    device_id.clone(),
                    connection_id.clone(),
                    Arc::clone(&host_keypair),
                    peer_tx.clone(),
                )
                .await
                .ok()
            } else {
                None
            };
            let mut p2p_open = false;
            let (splice_ev_tx, mut splice_ev_rx) = mpsc::channel::<SpliceEvent>(256);
            let mut splice_out_tx: Option<mpsc::Sender<SpliceOutbound>> = None;
            let mut splice_ready = false;

            let mut subscribed_topics: HashSet<String> = HashSet::new();
            let mut attached_terminal_id: Option<String> = None;
            let term_stream_key = format!("devterm:{connection_id}");
            let (term_tx, mut term_rx) = mpsc::channel::<Value>(256);
            let mut provider_updates = mgr.providers.subscribe();
            let mut bus_events = mgr.events.subscribe();

            let send_outbound = async |payload: Value,
                                       p2p_open: bool,
                                       splice_ready: bool,
                                       peer: &Option<RemoteWebRtcPeer>,
                                       splice_out_tx: &Option<mpsc::Sender<SpliceOutbound>>| {
                if p2p_open && let Some(p) = peer.as_ref() {
                    let _ = p.send_json(&payload).await;
                } else if splice_ready && let Some(tx) = splice_out_tx.as_ref() {
                    let _ = tx.try_send(SpliceOutbound::Json(payload));
                }
            };

            let mut establish_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(45));

            loop {
                let establish_sleep = async {
                    if let Some(dl) = establish_deadline {
                        tokio::time::sleep_until(dl).await;
                    } else {
                        std::future::pending::<()>().await;
                    }
                };
                tokio::select! {
                    _ = establish_sleep => {
                        debug!(connection_id = %connection_id, "device remote session handshake timed out; reclaiming peer");
                        break;
                    }
                    Some(ctrl) = ctrl_rx.recv() => {
                        match ctrl {
                            SessionControl::Signal(sig) => {
                                if splice_out_tx.is_none() && let Some(ref p) = peer {
                                    let _ = p.handle_signal(&sig, &peer_tx).await;
                                }
                            }
                            SessionControl::OpenSplice { relay_path, ticket, early_e2ee_hello } => {
                                if let Some(p) = peer.take() {
                                    p.close().await;
                                }
                                if p2p_open {
                                    p2p_open = false;
                                    mgr.bump_sessions(0, -1);
                                }
                                splice_ready = false;
                                establish_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(30));
                                splice_out_tx = Some(spawn_e2ee_splice_host(
                                    server_url.clone(),
                                    relay_path,
                                    token.clone(),
                                    device_id.clone(),
                                    connection_id.clone(),
                                    ticket,
                                    early_e2ee_hello,
                                    Arc::clone(&host_keypair),
                                    splice_ev_tx.clone(),
                                ));
                            }
                            SessionControl::Detach => break,
                        }
                    }
                    Some(sev) = splice_ev_rx.recv() => {
                        match sev {
                            SpliceEvent::Ready => {
                                splice_ready = true;
                                establish_deadline = None;
                                info!(connection_id = %connection_id, "AdeckDaemon device E2EE splice channel opened");
                            }
                            SpliceEvent::Message(payload) => {
                                if splice_ready {
                                    let replies = mgr.handle_device_payload(
                                        payload,
                                        &term_stream_key,
                                        &term_tx,
                                        &mut subscribed_topics,
                                        &mut attached_terminal_id,
                                    ).await;
                                    for reply in replies {
                                        send_outbound(reply, p2p_open, splice_ready, &peer, &splice_out_tx).await;
                                    }
                                }
                            }
                            SpliceEvent::Binary(_) => {}
                            SpliceEvent::Closed(reason) => {
                                debug!(connection_id = %connection_id, reason = %reason, "device E2EE splice closed");
                                break;
                            }
                        }
                    }
                    Some(ev) = peer_rx.recv() => {
                        match ev {
                            PeerEvent::Signal(sig) => {
                                let _ = ws_out.send(json!({
                                    "type": "signal",
                                    "connection_id": connection_id,
                                    "signal": sig,
                                })).await;
                            }
                            PeerEvent::Open => {
                                if splice_out_tx.is_none() && !p2p_open {
                                    p2p_open = true;
                                    establish_deadline = None;
                                    mgr.bump_sessions(0, 1);
                                    info!(connection_id = %connection_id, "AdeckDaemon device P2P channel opened");
                                }
                            }
                            PeerEvent::Message(payload) => {
                                if p2p_open {
                                    let replies = mgr.handle_device_payload(
                                        payload,
                                        &term_stream_key,
                                        &term_tx,
                                        &mut subscribed_topics,
                                        &mut attached_terminal_id,
                                    ).await;
                                    for reply in replies {
                                        send_outbound(reply, p2p_open, splice_ready, &peer, &splice_out_tx).await;
                                    }
                                }
                            }
                            PeerEvent::Binary(_) => {}
                            PeerEvent::Failure(reason) => {
                                debug!(connection_id = %connection_id, reason = %reason, "device P2P peer closed");
                                if let Some(p) = peer.take() {
                                    p.close().await;
                                }
                                let was_open = p2p_open;
                                if p2p_open {
                                    p2p_open = false;
                                    mgr.bump_sessions(0, -1);
                                }
                                if was_open && splice_out_tx.is_none() {
                                    let _ = ws_out.send(json!({
                                        "type": "detached",
                                        "connection_id": connection_id,
                                        "reason": "p2p_closed",
                                    })).await;
                                    break;
                                } else if splice_out_tx.is_none() {
                                    establish_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(15));
                                }
                            }
                        }
                    }
                    Some(frame) = term_rx.recv() => {
                        let mut tagged = frame;
                        if let (Some(tid), Some(obj)) = (attached_terminal_id.as_ref(), tagged.as_object_mut()) {
                            obj.entry("terminal_id".to_string()).or_insert_with(|| Value::String(tid.clone()));
                        }
                        send_outbound(tagged, p2p_open, splice_ready, &peer, &splice_out_tx).await;
                    }
                    Ok(update) = provider_updates.recv() => {
                        match update {
                            ProviderUpdateEvent::AgentsChanged if subscribed_topics.contains("agents") => {
                                let snap = mgr.stamped_agent_snapshot();
                                send_outbound(
                                    json!({"type": "event", "topic": "agents", "data": snap}),
                                    p2p_open, splice_ready, &peer, &splice_out_tx,
                                ).await;
                            }
                            ProviderUpdateEvent::TerminalsChanged if subscribed_topics.contains("terminals") => {
                                let items = mgr.providers.aggregated_terminals();
                                send_outbound(
                                    json!({"type": "event", "topic": "terminals", "data": {"items": items}}),
                                    p2p_open, splice_ready, &peer, &splice_out_tx,
                                ).await;
                            }
                            ProviderUpdateEvent::ProvidersChanged if subscribed_topics.contains("providers") => {
                                let list = mgr.providers.list_providers();
                                send_outbound(
                                    json!({"type": "event", "topic": "providers", "data": {"items": list}}),
                                    p2p_open, splice_ready, &peer, &splice_out_tx,
                                ).await;
                            }
                            _ => {}
                        }
                    }
                    Ok(bus_ev) = bus_events.recv() => {
                        if subscribed_topics.contains("bots")
                            && (bus_ev.event_type.starts_with("dispatch.")
                                || bus_ev.event_type.starts_with("attention.")
                                || bus_ev.event_type.starts_with("channel.")
                                || bus_ev.event_type.starts_with("session."))
                        {
                            let data = format_bot_topic_event(&bus_ev);
                            send_outbound(
                                json!({
                                    "type": "event",
                                    "topic": "bots",
                                    "data": data,
                                }),
                                p2p_open, splice_ready, &peer, &splice_out_tx,
                            ).await;
                        }
                    }
                    else => break,
                }
            }

            drop(splice_out_tx);
            if let Some(p) = peer.take() {
                p.close().await;
            }
            if attached_terminal_id.is_some() {
                mgr.providers.detach_terminal_stream(&term_stream_key).await;
            }
            sessions.lock().unwrap().remove(&connection_id);
            mgr.bump_sessions(-1, if p2p_open { -1 } else { 0 });
        });
    }

    async fn handle_device_payload(
        &self,
        payload: Value,
        term_stream_key: &str,
        term_tx: &mpsc::Sender<Value>,
        subscribed_topics: &mut HashSet<String>,
        attached_terminal_id: &mut Option<String>,
    ) -> Vec<Value> {
        let Some(kind) = payload.get("type").and_then(Value::as_str) else {
            return Vec::new();
        };
        match kind {
            "ping" => {
                let ts = payload.get("ts").cloned().unwrap_or_else(|| json!(0));
                vec![json!({"type": "pong", "ts": ts})]
            }
            "subscribe" => {
                let mut initial_events = Vec::new();
                if let Some(topics) = payload.get("topics").and_then(Value::as_array) {
                    for t in topics.iter().filter_map(Value::as_str) {
                        subscribed_topics.insert(t.to_string());
                        match t {
                            "agents" => {
                                initial_events.push(json!({
                                    "type": "event",
                                    "topic": "agents",
                                    "data": self.stamped_agent_snapshot(),
                                }));
                            }
                            "terminals" => {
                                initial_events.push(json!({
                                    "type": "event",
                                    "topic": "terminals",
                                    "data": {"items": self.providers.aggregated_terminals()},
                                }));
                            }
                            "providers" => {
                                initial_events.push(json!({
                                    "type": "event",
                                    "topic": "providers",
                                    "data": {"items": self.providers.list_providers()},
                                }));
                            }
                            "bots" => {
                                initial_events.push(json!({
                                    "type": "event",
                                    "topic": "bots",
                                    "data": self.bot_overview_snapshot().await,
                                }));
                            }
                            _ => {}
                        }
                    }
                }
                initial_events
            }
            "unsubscribe" => {
                if let Some(topics) = payload.get("topics").and_then(Value::as_array) {
                    for t in topics.iter().filter_map(Value::as_str) {
                        subscribed_topics.remove(t);
                    }
                }
                Vec::new()
            }
            "terminal_attach" => {
                let Some(tid) = payload
                    .get("terminal_id")
                    .and_then(Value::as_str)
                    .map(ToString::to_string)
                else {
                    return vec![json!({"type": "error", "code": "invalid_terminal_id"})];
                };
                if attached_terminal_id.is_some() {
                    self.providers.detach_terminal_stream(term_stream_key).await;
                }
                let provider_id = payload.get("provider_id").and_then(Value::as_str);
                match self
                    .providers
                    .attach_terminal_stream(
                        term_stream_key.to_string(),
                        tid.clone(),
                        term_tx.clone(),
                        provider_id,
                    )
                    .await
                {
                    Ok(_) => {
                        *attached_terminal_id = Some(tid.clone());
                        vec![json!({"type": "ack", "terminal_id": tid, "attached": true})]
                    }
                    Err(code) => vec![json!({"type": "error", "code": code, "terminal_id": tid})],
                }
            }
            "terminal_detach" => {
                if attached_terminal_id.take().is_some() {
                    self.providers.detach_terminal_stream(term_stream_key).await;
                }
                Vec::new()
            }
            "input" | "resize" | "sync" | "resume" | "output_ack" => {
                if attached_terminal_id.is_some() {
                    let _ = self
                        .providers
                        .forward_terminal_input(term_stream_key, payload)
                        .await;
                }
                Vec::new()
            }
            "rpc_request" => {
                let req_id = payload
                    .get("id")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                let method = payload.get("method").and_then(Value::as_str).unwrap_or("");
                let params = payload.get("params").cloned().unwrap_or_else(|| json!({}));
                let resp = self.dispatch_device_rpc(&req_id, method, params).await;
                vec![resp]
            }
            _ => Vec::new(),
        }
    }

    async fn dispatch_device_rpc(&self, req_id: &str, method: &str, params: Value) -> Value {
        let provider_id = params.get("provider_id").and_then(Value::as_str);
        if method.starts_with("bots.") && !self.status.lock().unwrap().bots_enabled {
            return json!({
                "type": "rpc_response",
                "id": req_id,
                "ok": false,
                "error": "bots_disabled",
            });
        }
        match method {
            "host.status" => json!({
                "type": "rpc_response",
                "id": req_id,
                "ok": true,
                "data": {
                    "host": self.status(),
                    "capabilities": self.advertised_capabilities(),
                    "providers": self.providers.list_providers(),
                }
            }),
            "bots.overview" | "bots.list" => json!({
                "type": "rpc_response",
                "id": req_id,
                "ok": true,
                "data": self.bot_overview_snapshot().await,
            }),
            "bots.conversations.list" => {
                let limit = params
                    .get("limit")
                    .and_then(Value::as_u64)
                    .map(|v| v.clamp(1, 100) as usize)
                    .unwrap_or(50);
                let device_id = self
                    .status
                    .lock()
                    .unwrap()
                    .server_device_id
                    .clone()
                    .unwrap_or_else(|| "local".to_string());
                let store = Arc::clone(&self.store);
                let broker = Arc::clone(&self.broker);
                let (sessions, active_ids) = tokio::task::spawn_blocking(move || {
                    let sessions = store.list_sessions(None, limit).unwrap_or_default();
                    let active_ids = crate::state::active_running_session_ids(&store, &broker);
                    (sessions, active_ids)
                })
                .await
                .unwrap_or_default();
                let items: Vec<Value> = sessions
                    .into_iter()
                    .map(|s| {
                        let title = s.title.trim();
                        let is_running = active_ids.contains(&s.id);
                        let (pinned, pinned_at) = session_pinned_metadata(&s);
                        let agent_id = s
                            .agent_id
                            .as_deref()
                            .map(str::trim)
                            .filter(|id| !id.is_empty())
                            .unwrap_or("assistant")
                            .to_string();
                        json!({
                            "id": s.id,
                            "device_id": device_id,
                            "agent_id": agent_id,
                            "title": if title.is_empty() { Value::Null } else { Value::String(title.to_string()) },
                            "preview": s.default_workspace.unwrap_or_default(),
                            "message_count": 0,
                            "has_active_run": is_running,
                            "active_run_state": if is_running { Value::String("running".to_string()) } else { Value::Null },
                            "pinned": pinned,
                            "pinned_at": pinned_at.map(Value::String).unwrap_or(Value::Null),
                            "created_at": s.created_at.to_rfc3339(),
                            "updated_at": s.updated_at.to_rfc3339(),
                        })
                    })
                    .collect();
                json!({
                    "type": "rpc_response",
                    "id": req_id,
                    "ok": true,
                    "data": { "items": items },
                })
            }
            "bots.conversations.snapshot" => {
                let requested_id = params
                    .get("conversation_id")
                    .and_then(Value::as_str)
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
                let include_rich_metadata = params
                    .get("include_rich_metadata")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let device_id = self
                    .status
                    .lock()
                    .unwrap()
                    .server_device_id
                    .clone()
                    .unwrap_or_else(|| "local".to_string());
                let store = Arc::clone(&self.store);
                let broker = Arc::clone(&self.broker);
                let agent_core = Arc::clone(&self.agent_core);
                let data_dir = self.data_dir.clone();
                let load_res = tokio::task::spawn_blocking(move || -> anyhow::Result<_> {
                    let session = if let Some(cid) = requested_id {
                        store
                            .get_session(&cid)?
                            .ok_or_else(|| anyhow::anyhow!("not_found"))?
                    } else if let Some(first) = store.list_sessions(None, 1)?.into_iter().next() {
                        first
                    } else {
                        let key = format!("remote:{}", Uuid::new_v4());
                        let (created, _) = store.resolve_or_create_session(
                            &key,
                            &[],
                            None,
                            ChannelKind::MacClient,
                            &json!({}),
                            None,
                            None,
                            None,
                            None,
                        )?;
                        created
                    };
                    let msg_limit = params
                        .get("limit")
                        .and_then(Value::as_u64)
                        .map(|v| v.clamp(1, 2000) as usize)
                        .unwrap_or(500);
                    let msgs = store.list_messages(&session.id, msg_limit).unwrap_or_default();
                    let is_running = crate::state::active_running_session_ids(&store, &broker)
                        .contains(&session.id);
                    let open_attentions: Vec<_> = store
                        .list_attentions(true)
                        .unwrap_or_default()
                        .into_iter()
                        .filter(|att| {
                            att.session_id.as_deref() == Some(session.id.as_str())
                                || att.session_id.is_none()
                        })
                        .collect();
                    Ok((session, msgs, is_running, open_attentions))
                })
                .await;
                let res: anyhow::Result<Value> = match load_res {
                    Ok(Ok((session, raw_msgs, is_running, open_attentions))) => {
                        let (formatted_msgs, live_transcript_turn) = if include_rich_metadata {
                            let enrichment = crate::bot_transcript::enrich_bot_session_with_parts(
                                &self.store,
                                &agent_core,
                                &data_dir,
                                &session,
                                raw_msgs,
                                is_running,
                            )
                            .await;
                            let msgs: Vec<Value> = enrichment
                                .messages
                                .iter()
                                .enumerate()
                                .map(|(idx, m)| {
                                    let op_id = m
                                        .metadata
                                        .get("client_operation_id")
                                        .cloned()
                                        .unwrap_or(Value::Null);
                                    let mut obj = json!({
                                        "id": m.id,
                                        "run_id": m.turn_id,
                                        "ordinal": idx + 1,
                                        "role": m.role,
                                        "content": m.content,
                                        "status": "final",
                                        "revision": 1,
                                        "operation_id": op_id,
                                        "created_at": m.created_at.to_rfc3339(),
                                        "updated_at": m.created_at.to_rfc3339(),
                                    });
                                    if let Some(acts) = m.metadata.get("activities") {
                                        obj["activities"] = acts.clone();
                                    }
                                    if let Some(diffs) = m.metadata.get("diffs") {
                                        obj["diffs"] = diffs.clone();
                                    }
                                    if let Some(usage) = m.metadata.get("usage") {
                                        obj["usage"] = usage.clone();
                                    }
                                    if let Some(responses) = m.metadata.get("responses") {
                                        obj["responses"] = responses.clone();
                                    }
                                    if let Some(started) = m.metadata.get("turn_started_at_secs") {
                                        obj["turn_started_at_secs"] = started.clone();
                                    }
                                    if let Some(ended) = m.metadata.get("turn_ended_at_secs") {
                                        obj["turn_ended_at_secs"] = ended.clone();
                                    }
                                    obj
                                })
                                .collect();
                            (msgs, enrichment.live_transcript_turn)
                        } else {
                            (
                                format_compact_remote_bot_messages(
                                    &raw_msgs,
                                    MAX_REMOTE_BOT_SNAPSHOT_BYTES,
                                ),
                                None,
                            )
                        };
                        let count = formatted_msgs.len();
                        let title = session.title.trim();
                        let agent_id = session
                            .agent_id
                            .as_deref()
                            .map(str::trim)
                            .filter(|id| !id.is_empty())
                            .unwrap_or("assistant")
                            .to_string();
                        let updated_iso = session.updated_at.to_rfc3339();
                        let active_run = if is_running {
                            json!({
                                "id": format!("daemon-{}", session.id),
                                "user_message_id": "",
                                "assistant_message_id": "",
                                "state": "running",
                                "submission_operation_id": "",
                                "dispatch_generation": 1,
                                "error_code": Value::Null,
                                "created_at": updated_iso,
                                "updated_at": updated_iso,
                                "started_at": updated_iso,
                                "finished_at": Value::Null,
                            })
                        } else {
                            Value::Null
                        };
                        let (pinned, pinned_at) = session_pinned_metadata(&session);
                        let default_workspace = session
                            .default_workspace
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty());
                        let mut snap = json!({
                            "id": session.id,
                            "device_id": device_id,
                            "agent_id": agent_id,
                            "title": if title.is_empty() { Value::Null } else { Value::String(title.to_string()) },
                            "default_workspace": default_workspace.map(|s| Value::String(s.to_string())).unwrap_or(Value::Null),
                            "version": count.max(1),
                            "latest_event_sequence": count,
                            "messages": formatted_msgs,
                            "active_run": active_run,
                            "actions": [],
                            "open_attentions": open_attentions,
                            "host": { "online": true, "supported": true },
                            "pinned": pinned,
                            "pinned_at": pinned_at.map(Value::String).unwrap_or(Value::Null),
                            "created_at": session.created_at.to_rfc3339(),
                            "updated_at": updated_iso,
                        });
                        if let Some(live_turn) = live_transcript_turn {
                            snap["live_transcript_turn"] = live_turn;
                        }
                        Ok(snap)
                    }
                    Ok(Err(err)) => Err(err),
                    Err(_) => Err(anyhow::anyhow!("internal_error")),
                };
                match res {
                    Ok(data) => json!({"type": "rpc_response", "id": req_id, "ok": true, "data": data}),
                    Err(err) => json!({"type": "rpc_response", "id": req_id, "ok": false, "error": err.to_string()}),
                }
            }
            "bots.conversations.create" => {
                let title = params
                    .get("title")
                    .and_then(Value::as_str)
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
                let agent_id = params
                    .get("agent_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("assistant")
                    .to_string();
                let device_id = self
                    .status
                    .lock()
                    .unwrap()
                    .server_device_id
                    .clone()
                    .unwrap_or_else(|| "local".to_string());
                let store = Arc::clone(&self.store);
                let res = tokio::task::spawn_blocking(move || -> anyhow::Result<Value> {
                    if agent_id != "assistant" && store.get_agent(&agent_id)?.is_none() {
                        anyhow::bail!("bot_not_found");
                    }
                    let key = format!("remote:{}", Uuid::new_v4());
                    let (mut session, _) = store.resolve_or_create_session(
                        &key,
                        &[],
                        None,
                        ChannelKind::MacClient,
                        &json!({}),
                        title.as_deref(),
                        None,
                        None,
                        None,
                    )?;
                    store.set_session_agent(&session.id, Some(&agent_id))?;
                    session.agent_id = Some(agent_id.clone());
                    let t = session.title.trim();
                    Ok(json!({
                        "id": session.id,
                        "device_id": device_id,
                        "agent_id": agent_id,
                        "title": if t.is_empty() { Value::Null } else { Value::String(t.to_string()) },
                        "default_workspace": session.default_workspace.as_deref().map(str::trim).filter(|s| !s.is_empty()).map(|s| Value::String(s.to_string())).unwrap_or(Value::Null),
                        "version": 1,
                        "latest_event_sequence": 0,
                        "messages": [],
                        "active_run": Value::Null,
                        "actions": [],
                        "host": { "online": true, "supported": true },
                        "pinned": false,
                        "pinned_at": Value::Null,
                        "created_at": session.created_at.to_rfc3339(),
                        "updated_at": session.updated_at.to_rfc3339(),
                    }))
                })
                .await;
                match res {
                    Ok(Ok(data)) => json!({"type": "rpc_response", "id": req_id, "ok": true, "data": data}),
                    Ok(Err(err)) => json!({"type": "rpc_response", "id": req_id, "ok": false, "error": err.to_string()}),
                    Err(_) => json!({"type": "rpc_response", "id": req_id, "ok": false, "error": "internal_error"}),
                }
            }
            "bots.conversations.update" => {
                let cid = params
                    .get("conversation_id")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                let title_update = params
                    .get("title")
                    .map(|val| val.as_str().unwrap_or("").to_string());
                let pinned_update = params.get("pinned").and_then(Value::as_bool);
                let device_id = self
                    .status
                    .lock()
                    .unwrap()
                    .server_device_id
                    .clone()
                    .unwrap_or_else(|| "local".to_string());
                let store = Arc::clone(&self.store);
                let res = tokio::task::spawn_blocking(move || -> anyhow::Result<Value> {
                    let mut updated = if let Some(next_title) = title_update {
                        store
                            .update_session_title(&cid, &next_title)?
                            .ok_or_else(|| anyhow::anyhow!("not_found"))?
                    } else {
                        store
                            .get_session(&cid)?
                            .ok_or_else(|| anyhow::anyhow!("not_found"))?
                    };
                    if let Some(pinned_val) = pinned_update {
                        updated = store
                            .update_session_pinned(&updated.id, pinned_val)?
                            .ok_or_else(|| anyhow::anyhow!("not_found"))?;
                    }
                    let t = updated.title.trim();
                    let agent_id = updated
                        .agent_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|id| !id.is_empty())
                        .unwrap_or("assistant")
                        .to_string();
                    let (pinned, pinned_at) = session_pinned_metadata(&updated);
                    Ok(json!({
                        "id": updated.id,
                        "device_id": device_id,
                        "agent_id": agent_id,
                        "title": if t.is_empty() { Value::Null } else { Value::String(t.to_string()) },
                        "preview": updated.default_workspace.unwrap_or_default(),
                        "message_count": 0,
                        "has_active_run": false,
                        "active_run_state": Value::Null,
                        "pinned": pinned,
                        "pinned_at": pinned_at.map(Value::String).unwrap_or(Value::Null),
                        "created_at": updated.created_at.to_rfc3339(),
                        "updated_at": updated.updated_at.to_rfc3339(),
                    }))
                })
                .await;
                match res {
                    Ok(Ok(data)) => json!({"type": "rpc_response", "id": req_id, "ok": true, "data": data}),
                    Ok(Err(err)) => json!({"type": "rpc_response", "id": req_id, "ok": false, "error": err.to_string()}),
                    Err(_) => json!({"type": "rpc_response", "id": req_id, "ok": false, "error": "internal_error"}),
                }
            }
            "bots.conversations.delete" => {
                let cid = params
                    .get("conversation_id")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                let store = Arc::clone(&self.store);
                let cid_ret = cid.clone();
                let res = tokio::task::spawn_blocking(move || store.delete_session(&cid)).await;
                match res {
                    Ok(Ok(deleted)) => json!({"type": "rpc_response", "id": req_id, "ok": true, "data": { "deleted": deleted, "id": cid_ret }}),
                    Ok(Err(err)) => json!({"type": "rpc_response", "id": req_id, "ok": false, "error": err.to_string()}),
                    Err(_) => json!({"type": "rpc_response", "id": req_id, "ok": false, "error": "internal_error"}),
                }
            }
            "bots.messages.submit" => {
                let cid = params
                    .get("conversation_id")
                    .and_then(Value::as_str)
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
                let text = params
                    .get("text")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim()
                    .to_string();
                let op_id = params
                    .get("operation_id")
                    .and_then(Value::as_str)
                    .map(ToString::to_string)
                    .unwrap_or_else(|| Uuid::new_v4().to_string());
                let expected_version = params
                    .get("expected_version")
                    .and_then(Value::as_u64)
                    .unwrap_or(1);
                let requested_agent_id = params
                    .get("agent_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let overrides = parse_bot_submit_overrides(&params);
                let raw_attachments = match extract_raw_remote_attachments(&params) {
                    Ok(items) => items,
                    Err(code) => {
                        return json!({"type": "rpc_response", "id": req_id, "ok": false, "error": code});
                    }
                };
                if text.is_empty() && raw_attachments.is_empty() {
                    return json!({"type": "rpc_response", "id": req_id, "ok": false, "error": "empty_message"});
                }
                let store = Arc::clone(&self.store);
                let broker_check = Arc::clone(&self.broker);
                let data_dir = self.data_dir.clone();
                let text_for_store = text.clone();
                let op_id_for_store = op_id.clone();
                let agent_id_for_store = requested_agent_id.clone();
                let workspace_for_store = overrides.workspace_path.clone();
                let session_res = tokio::task::spawn_blocking(
                    move || -> anyhow::Result<(adeck_daemon_core::Session, bool, String, Vec<String>)> {
                        let session = if let Some(id) = cid {
                            store
                                .get_session(&id)?
                                .ok_or_else(|| anyhow::anyhow!("not_found"))?
                        } else {
                            let agent_id = agent_id_for_store.unwrap_or_else(|| "assistant".to_string());
                            if agent_id != "assistant" && store.get_agent(&agent_id)?.is_none() {
                                anyhow::bail!("bot_not_found");
                            }
                            let key = format!("remote:{}", Uuid::new_v4());
                            let title_preview: String = if text_for_store.is_empty() {
                                "Image attachment".to_string()
                            } else {
                                text_for_store.chars().take(48).collect()
                            };
                            let (mut created, _) = store.resolve_or_create_session(
                                &key,
                                &[],
                                None,
                                ChannelKind::MacClient,
                                &json!({}),
                                Some(&title_preview),
                                None,
                                workspace_for_store.as_deref(),
                                None,
                            )?;
                            store.set_session_agent(&created.id, Some(&agent_id))?;
                            created.agent_id = Some(agent_id);
                            created
                        };
                        // Deduplicate repeated client submissions sharing the same operation_id.
                        let recent = store.list_messages(&session.id, 30).unwrap_or_default();
                        if let Some(existing) = recent.iter().find(|m| {
                            m.role == "user"
                                && m.metadata
                                    .get("client_operation_id")
                                    .and_then(Value::as_str)
                                    == Some(op_id_for_store.as_str())
                        }) {
                            let existing_paths: Vec<String> = existing
                                .metadata
                                .get("attachment_paths")
                                .and_then(Value::as_array)
                                .map(|arr| {
                                    arr.iter()
                                        .filter_map(Value::as_str)
                                        .map(ToString::to_string)
                                        .collect()
                                })
                                .unwrap_or_default();
                            return Ok((session, true, existing.content.clone(), existing_paths));
                        }
                        if crate::state::active_running_session_ids(&store, &broker_check)
                            .contains(&session.id)
                        {
                            anyhow::bail!("bot_busy");
                        }
                        let attachment_paths = if raw_attachments.is_empty() {
                            Vec::new()
                        } else {
                            materialize_remote_attachments(&data_dir, &raw_attachments)
                                .map_err(|code| anyhow::anyhow!(code))?
                        };
                        let final_prompt = append_attachment_lines(&text_for_store, &attachment_paths);
                        if final_prompt.trim().is_empty() {
                            anyhow::bail!("empty_message");
                        }
                        let mut msg_meta = json!({
                            "source": "e2ee_device",
                            "client_operation_id": op_id_for_store,
                        });
                        if !attachment_paths.is_empty() {
                            msg_meta["attachment_paths"] = json!(&attachment_paths);
                        }
                        store.append_message(
                            &session.id,
                            None,
                            "user",
                            &final_prompt,
                            &msg_meta,
                        )?;
                        Ok((session, false, final_prompt, attachment_paths))
                    },
                )
                .await;
                let (session, deduplicated, final_prompt, attachment_paths) = match session_res {
                    Ok(Ok(tuple)) => tuple,
                    Ok(Err(err)) => return json!({"type": "rpc_response", "id": req_id, "ok": false, "error": err.to_string()}),
                    Err(_) => return json!({"type": "rpc_response", "id": req_id, "ok": false, "error": "internal_error"}),
                };
                if deduplicated {
                    let now_str = chrono::Utc::now().to_rfc3339();
                    let mut data = json!({
                        "conversation_id": session.id,
                        "version": expected_version,
                        "run": {
                            "id": format!("dedup-{}", op_id),
                            "user_message_id": "",
                            "assistant_message_id": "",
                            "state": "running",
                            "operation_id": op_id,
                            "dispatch_generation": 1,
                            "error_code": Value::Null,
                            "created_at": now_str,
                            "updated_at": now_str,
                            "started_at": now_str,
                            "finished_at": Value::Null,
                        },
                        "deduplicated": true,
                    });
                    if !attachment_paths.is_empty() {
                        data["attachment_paths"] = json!(&attachment_paths);
                    }
                    return json!({
                        "type": "rpc_response",
                        "id": req_id,
                        "ok": true,
                        "data": data,
                    });
                }
                if overrides.permission_mode.is_some() {
                    self.ingress.set_session_permission_mode(
                        &session.id,
                        overrides.permission_mode.as_deref(),
                    );
                }
                let run_id = Uuid::new_v4().to_string();
                let user_msg_id = Uuid::new_v4().to_string();
                let assistant_msg_id = Uuid::new_v4().to_string();
                let now_str = chrono::Utc::now().to_rfc3339();
                let broker = Arc::clone(&self.broker);
                let store_bg = Arc::clone(&self.store);
                let events_bg = self.events.clone();
                let sid_bg = session.id.clone();
                let agent_id_bg = session.agent_id.clone();
                let run_id_bg = run_id.clone();
                let bin_bg = self.adeck_daemon_bin.clone();
                let sock_bg = self.bridge_control_socket.clone();
                let base_bg = self.bridge_base_url.clone();
                tokio::spawn(async move {
                    let turn_res = broker
                        .run_coordinator_turn(CoordinatorTurnRequest {
                            session_id: sid_bg.clone(),
                            prompt: final_prompt,
                            agent_id: agent_id_bg,
                            coordinator_cli: overrides.coordinator_cli,
                            model: overrides.model,
                            reasoning_effort: overrides.reasoning_effort,
                            permission_mode: overrides.permission_mode,
                            workspace_path: overrides.workspace_path,
                            bridge_control_socket: sock_bg,
                            bridge_base_url: base_bg,
                            adeck_daemon_bin: bin_bg,
                        })
                        .await;
                    let status = match turn_res {
                        Ok(res) => {
                            let _ = store_bg.append_message(
                                &sid_bg,
                                Some(&run_id_bg),
                                "assistant",
                                &res.reply,
                                &json!({"coordinator_cli": res.coordinator_cli, "exit_code": res.exit_code}),
                            );
                            if res.exit_code == 0 { "final" } else { "failed" }
                        }
                        Err(err) if is_coordinator_turn_canceled(&err) => "canceled",
                        Err(_) => "failed",
                    };
                    events_bg.emit_ephemeral(
                        "session.bot_updated",
                        Some(&sid_bg),
                        None,
                        None,
                        json!({
                            "kind": "bot_updated",
                            "conversation_id": sid_bg,
                            "run_id": run_id_bg,
                            "status": status,
                        }),
                    );
                });
                let mut data = json!({
                    "conversation_id": session.id,
                    "version": expected_version + 1,
                    "run": {
                        "id": run_id,
                        "user_message_id": user_msg_id,
                        "assistant_message_id": assistant_msg_id,
                        "state": "running",
                        "operation_id": op_id,
                        "dispatch_generation": 1,
                        "error_code": Value::Null,
                        "created_at": now_str,
                        "updated_at": now_str,
                        "started_at": now_str,
                        "finished_at": Value::Null,
                    },
                    "deduplicated": false,
                });
                if !attachment_paths.is_empty() {
                    data["attachment_paths"] = json!(&attachment_paths);
                }
                json!({
                    "type": "rpc_response",
                    "id": req_id,
                    "ok": true,
                    "data": data,
                })
            }
            "bots.runs.cancel" => {
                let cid = params
                    .get("conversation_id")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let report = crate::state::stop_session_execution(
                    &self.store,
                    &self.broker,
                    &self.ingress,
                    cid,
                )
                .await;
                json!({
                    "type": "rpc_response",
                    "id": req_id,
                    "ok": true,
                    "data": { "canceled": report.any_stopped(), "report": report },
                })
            }
            "bots.attentions.resolve" => {
                let att_id = params
                    .get("attention_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if att_id.is_empty() {
                    json!({
                        "type": "rpc_response",
                        "id": req_id,
                        "ok": false,
                        "error": "missing_attention_id",
                    })
                } else {
                    let allow = params
                        .get("allow")
                        .and_then(Value::as_bool)
                        .unwrap_or_else(|| {
                            params
                                .get("decision")
                                .and_then(Value::as_str)
                                .map(|d| !d.eq_ignore_ascii_case("deny"))
                                .unwrap_or(true)
                        });
                    let decision = params
                        .get("decision")
                        .and_then(Value::as_str)
                        .map(ToString::to_string)
                        .unwrap_or_else(|| if allow { "allow".to_string() } else { "deny".to_string() });
                    let answer = params
                        .get("answer")
                        .and_then(Value::as_str)
                        .map(ToString::to_string)
                        .unwrap_or_else(|| decision.clone());
                    let state = if allow {
                        adeck_daemon_core::models::AttentionState::Resolved
                    } else {
                        adeck_daemon_core::models::AttentionState::Dismissed
                    };
                    let resolution = json!({
                        "decision": decision,
                        "answer": answer,
                    });
                    match self.ingress.resolve_attention(att_id, state, resolution) {
                        Ok(Some(updated)) => json!({
                            "type": "rpc_response",
                            "id": req_id,
                            "ok": true,
                            "data": { "ok": true, "attention": updated },
                        }),
                        Ok(None) => json!({
                            "type": "rpc_response",
                            "id": req_id,
                            "ok": false,
                            "error": "attention_not_found",
                        }),
                        Err(err) => json!({
                            "type": "rpc_response",
                            "id": req_id,
                            "ok": false,
                            "error": err.to_string(),
                        }),
                    }
                }
            }
            "agents.snapshot" => json!({
                "type": "rpc_response",
                "id": req_id,
                "ok": true,
                "data": self.stamped_agent_snapshot(),
            }),
            "agents.action" => {
                let op_id = params
                    .get("operation_id")
                    .and_then(Value::as_str)
                    .map(ToString::to_string)
                    .unwrap_or_else(|| Uuid::new_v4().to_string());
                let action = params.get("action").and_then(Value::as_str).unwrap_or("");
                let mut payload = params.get("payload").cloned().unwrap_or_else(|| json!({}));
                let mut resolved_uploaded_paths: Vec<String> = Vec::new();
                if matches!(action, "send_message" | "launch") {
                    let text_key = if action == "launch" { "task" } else { "text" };
                    match resolve_uploaded_attachments_in_agent_payload(
                        &self.data_dir,
                        &mut payload,
                        text_key,
                    ) {
                        Ok(paths) => resolved_uploaded_paths = paths,
                        Err(code) => {
                            return json!({
                                "type": "rpc_response",
                                "id": req_id,
                                "ok": false,
                                "error": code,
                            });
                        }
                    }
                }
                let res = self
                    .providers
                    .forward_agent_action(&op_id, action, payload, provider_id)
                    .await;
                if let Some(err) = res.get("error").and_then(Value::as_str) {
                    json!({"type": "rpc_response", "id": req_id, "ok": false, "error": err})
                } else {
                    let mut data = res.get("data").cloned().unwrap_or(res);
                    if !resolved_uploaded_paths.is_empty()
                        && let Some(obj) = data.as_object_mut()
                    {
                        let mut merged: Vec<String> = obj
                            .get("attachment_paths")
                            .and_then(Value::as_array)
                            .map(|arr| {
                                arr.iter()
                                    .filter_map(Value::as_str)
                                    .map(ToString::to_string)
                                    .collect()
                            })
                            .unwrap_or_default();
                        merged.extend(resolved_uploaded_paths);
                        obj.insert("attachment_paths".to_string(), json!(merged));
                    }
                    json!({"type": "rpc_response", "id": req_id, "ok": true, "data": data})
                }
            }
            "agents.detail" => {
                let res = resolve_agent_detail_packet(
                    &self.providers,
                    &self.agent_core,
                    &self.data_dir,
                    &params,
                    provider_id,
                    true,
                )
                .await;
                wrap_command_rpc_reply(req_id, res, "detail")
            }
            "agents.history" => {
                let res = resolve_agent_history_packet(
                    &self.agent_core,
                    &self.store,
                    &self.data_dir,
                    &params,
                )
                .await;
                wrap_command_rpc_reply(req_id, res, "history")
            }
            "sessions.search" => {
                let search_params = crate::session_search::UnifiedSearchParams::from_value(&params);
                let data = crate::session_search::execute_unified_session_search(
                    &self.providers,
                    &self.agent_core,
                    &self.store,
                    &self.data_dir,
                    search_params,
                )
                .await;
                json!({"type": "rpc_response", "id": req_id, "ok": true, "data": data})
            }
            "agents.sessions" => {
                let mut map = params.as_object().cloned().unwrap_or_default();
                let requested_cwd = map
                    .get("cwd")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                let home_dir = PathBuf::from(std::env::var("HOME").unwrap_or_default());
                let exclusion = crate::agent_api::BotExecutionExclusionFilter::from_store(
                    &self.store,
                    &self.data_dir,
                    &home_dir,
                );
                if exclusion.is_managed_bot_path(&requested_cwd) {
                    return json!({
                        "type": "rpc_response",
                        "id": req_id,
                        "ok": true,
                        "data": [],
                    });
                }
                map.insert("type".into(), Value::String("agent_sessions_command".into()));
                let mut res = self
                    .providers
                    .forward_command_packet("agents", map, provider_id, None, None)
                    .await;
                if let Some(arr) = res.get_mut("sessions").and_then(Value::as_array_mut) {
                    arr.retain(|entry| {
                        let sid = entry.get("id").and_then(Value::as_str).unwrap_or("");
                        let title = entry.get("title").and_then(Value::as_str).unwrap_or("");
                        !exclusion.matches(sid, &requested_cwd, "", title)
                    });
                }
                wrap_command_rpc_reply(req_id, res, "sessions")
            }
            "terminals.list" => json!({
                "type": "rpc_response",
                "id": req_id,
                "ok": true,
                "data": {"items": self.providers.aggregated_terminals()},
            }),
            "terminals.create" => {
                let op_id = params
                    .get("operation_id")
                    .and_then(Value::as_str)
                    .map(ToString::to_string)
                    .unwrap_or_else(|| Uuid::new_v4().to_string());
                let res = self
                    .providers
                    .forward_terminal_command("create", &op_id, None, provider_id)
                    .await;
                if let Some(err) = res.get("error").and_then(Value::as_str) {
                    json!({"type": "rpc_response", "id": req_id, "ok": false, "error": err})
                } else {
                    json!({"type": "rpc_response", "id": req_id, "ok": true, "data": res.get("data").cloned().unwrap_or(res)})
                }
            }
            "terminals.close" => {
                let op_id = params
                    .get("operation_id")
                    .and_then(Value::as_str)
                    .map(ToString::to_string)
                    .unwrap_or_else(|| Uuid::new_v4().to_string());
                let tid = params.get("terminal_id").and_then(Value::as_str);
                let res = self
                    .providers
                    .forward_terminal_command("close", &op_id, tid, provider_id)
                    .await;
                if let Some(err) = res.get("error").and_then(Value::as_str) {
                    json!({"type": "rpc_response", "id": req_id, "ok": false, "error": err})
                } else {
                    json!({"type": "rpc_response", "id": req_id, "ok": true, "data": res.get("data").cloned().unwrap_or(res)})
                }
            }
            "directories.list" => {
                let res = self
                    .dispatch_file_rpc("directory_command", &params, provider_id)
                    .await;
                wrap_command_rpc_reply(req_id, res, "listing")
            }
            "files.list" => {
                let res = self
                    .dispatch_file_rpc("file_list_command", &params, provider_id)
                    .await;
                wrap_command_rpc_reply(req_id, res, "listing")
            }
            "files.stat" => {
                let res = self
                    .dispatch_file_rpc("file_stat_command", &params, provider_id)
                    .await;
                wrap_command_rpc_reply(req_id, res, "stat")
            }
            "files.chunk" => {
                let res = self
                    .dispatch_file_rpc("file_chunk_command", &params, provider_id)
                    .await;
                wrap_command_rpc_reply(req_id, res, "chunk")
            }
            _ => json!({
                "type": "rpc_response",
                "id": req_id,
                "ok": false,
                "error": "unknown_method",
            }),
        }
    }

    fn stamped_agent_snapshot(&self) -> Value {
        let device_id = self
            .status
            .lock()
            .unwrap()
            .server_device_id
            .clone()
            .unwrap_or_else(|| "local".to_string());
        let mut snap = self.providers.aggregated_agent_snapshot();
        for item in &mut snap.agents {
            if let Some(obj) = item.as_object_mut() {
                obj.entry("device_id".to_string())
                    .or_insert_with(|| Value::String(device_id.clone()));
            }
        }
        for prompt in &mut snap.prompts {
            if let Some(obj) = prompt.as_object_mut() {
                obj.entry("device_id".to_string())
                    .or_insert_with(|| Value::String(device_id.clone()));
            }
        }
        json!({
            "device_id": device_id,
            "revision": snap.revision,
            "agents": snap.agents,
            "prompts": snap.prompts,
            "catalog": snap.catalog,
        })
    }

    async fn bot_overview_snapshot(&self) -> Value {
        // Offload synchronous SQLite queries onto Tokio's blocking pool so the
        // async event loop stays strictly non-blocking under concurrent P2P traffic.
        let store = Arc::clone(&self.store);
        let (agents, channels, dispatches, attentions, sessions, runtime_defaults) =
            tokio::task::spawn_blocking(move || {
                (
                    store.list_agents().unwrap_or_default(),
                    store.list_channels().unwrap_or_default(),
                    store.list_dispatches(None, false, 50).unwrap_or_default(),
                    store.list_attentions(true).unwrap_or_default(),
                    store.list_sessions(None, 50).unwrap_or_default(),
                    store.load_runtime_defaults().unwrap_or_default(),
                )
            })
            .await
            .unwrap_or_default();
        json!({
            "agents": agents,
            "channels": channels,
            "dispatches": dispatches,
            "attentions": attentions,
            "sessions": sessions,
            "runtime_defaults": runtime_defaults,
            "providers": self.providers.list_providers(),
        })
    }

    async fn dispatch_file_rpc(
        &self,
        command_type: &str,
        params: &Value,
        provider_id: Option<&str>,
    ) -> Value {
        if self
            .providers
            .resolve_provider_for_capability("files", provider_id)
            .is_some()
        {
            let mut map = params.as_object().cloned().unwrap_or_default();
            map.insert("type".into(), Value::String(command_type.to_string()));
            return self
                .providers
                .forward_command_packet("files", map, provider_id, None, None)
                .await;
        }
        let kind = command_type.to_string();
        let params_owned = params.clone();
        tokio::task::spawn_blocking(move || {
            crate::remote_files::handle_local_file_command(&kind, &params_owned)
        })
        .await
        .unwrap_or_else(|_| json!({"ok": false, "error": "internal_error"}))
    }

    fn bump_sessions(&self, total_delta: isize, p2p_delta: isize) {
        {
            let mut guard = self.status.lock().unwrap();
            guard.active_sessions = guard.active_sessions.saturating_add_signed(total_delta);
            guard.active_p2p_sessions = guard.active_p2p_sessions.saturating_add_signed(p2p_delta);
        }
        self.emit_status_changed();
    }
}

const MAX_REMOTE_ATTACHMENT_BYTES: usize = 200_000;
const MAX_REMOTE_ATTACHMENTS_PER_MESSAGE: usize = 6;
const MAX_REMOTE_ATTACHMENTS_TOTAL_BYTES: u64 = 1_073_741_824;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct BotSubmitOverrides {
    coordinator_cli: Option<String>,
    model: Option<String>,
    reasoning_effort: Option<String>,
    permission_mode: Option<String>,
    workspace_path: Option<String>,
}

fn parse_bot_submit_overrides(params: &Value) -> BotSubmitOverrides {
    let coordinator_cli = params
        .get("coordinator_cli")
        .or_else(|| params.get("executor"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);
    let model = params
        .get("model")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);
    let reasoning_effort = adeck_agent_core::transcript_signals::normalize_effort(
        params.get("reasoning_effort").and_then(Value::as_str),
    );
    let permission_mode = adeck_agent_core::transcript_signals::normalize_permission_mode(
        params.get("permission_mode").and_then(Value::as_str),
    );
    let workspace_path = params
        .get("workspace_path")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.contains('\0'))
        .map(ToString::to_string);
    BotSubmitOverrides {
        coordinator_cli,
        model,
        reasoning_effort,
        permission_mode,
        workspace_path,
    }
}

fn extract_raw_remote_attachments(params: &Value) -> std::result::Result<Vec<Value>, &'static str> {
    let mut out = Vec::new();
    if let Some(single) = params.get("attachment")
        && !single.is_null()
    {
        out.push(single.clone());
    }
    if let Some(multi) = params.get("attachments")
        && !multi.is_null()
    {
        let arr = multi.as_array().ok_or("invalid_attachment")?;
        for item in arr.iter().take(MAX_REMOTE_ATTACHMENTS_PER_MESSAGE) {
            if out.len() >= MAX_REMOTE_ATTACHMENTS_PER_MESSAGE {
                break;
            }
            out.push(item.clone());
        }
    }
    Ok(out)
}

fn remote_attachments_root_dir(data_dir: &Path) -> PathBuf {
    crate::remote_files::remote_attachments_root_dir(data_dir)
}

fn set_private_permissions(path: &Path, mode: u32) {
    crate::remote_files::set_private_permissions(path, mode);
}

/// Validates and extracts pre-uploaded (`kind == "uploaded_path"`) attachments
/// from an `agents.action` payload, appending formatted attachment lines to
/// `text_key` while preserving any inline JPEG attachments for the provider.
fn resolve_uploaded_attachments_in_agent_payload(
    data_dir: &Path,
    payload: &mut Value,
    text_key: &str,
) -> std::result::Result<Vec<String>, &'static str> {
    let Some(obj) = payload.as_object_mut() else {
        return Ok(Vec::new());
    };
    let mut raw_items: Vec<Value> = Vec::new();
    if let Some(single) = obj.get("attachment")
        && !single.is_null()
    {
        raw_items.push(single.clone());
    }
    if let Some(multi) = obj.get("attachments")
        && !multi.is_null()
    {
        let arr = multi.as_array().ok_or("invalid_attachment")?;
        for item in arr.iter().take(MAX_REMOTE_ATTACHMENTS_PER_MESSAGE) {
            if raw_items.len() >= MAX_REMOTE_ATTACHMENTS_PER_MESSAGE {
                break;
            }
            raw_items.push(item.clone());
        }
    }
    if raw_items.is_empty() {
        return Ok(Vec::new());
    }

    let mut remaining_inline: Vec<Value> = Vec::new();
    let mut uploaded_paths: Vec<String> = Vec::new();
    let mut uploaded_lines: Vec<String> = Vec::new();
    for item in raw_items {
        let is_uploaded = item
            .get("kind")
            .and_then(Value::as_str)
            .is_some_and(|k| k == "uploaded_path")
            || (item.get("path").and_then(Value::as_str).is_some()
                && item.get("data").and_then(Value::as_str).is_none());
        if !is_uploaded {
            remaining_inline.push(item);
            continue;
        }
        let raw_path = item
            .get("path")
            .and_then(Value::as_str)
            .ok_or("invalid_attachment")?;
        let canonical =
            crate::remote_files::validate_uploaded_attachment_path(data_dir, raw_path)?;
        let path_str = canonical.to_string_lossy().to_string();
        let media_type = item.get("media_type").and_then(Value::as_str);
        uploaded_lines.push(crate::remote_files::format_attachment_line(
            &path_str, media_type,
        ));
        uploaded_paths.push(path_str);
    }

    if uploaded_paths.is_empty() {
        return Ok(Vec::new());
    }

    obj.remove("attachment");
    obj.remove("attachments");
    if remaining_inline.len() == 1 {
        obj.insert("attachment".to_string(), remaining_inline.remove(0));
    } else if remaining_inline.len() > 1 {
        obj.insert("attachments".to_string(), Value::Array(remaining_inline));
    }

    let existing = obj
        .get(text_key)
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim();
    let mut parts: Vec<String> = Vec::with_capacity(uploaded_lines.len() + 1);
    if !existing.is_empty() {
        parts.push(existing.to_string());
    }
    parts.extend(uploaded_lines);
    obj.insert(text_key.to_string(), Value::String(parts.join("\n\n")));
    Ok(uploaded_paths)
}

fn materialize_remote_attachments(
    data_dir: &Path,
    raw_attachments: &[Value],
) -> std::result::Result<Vec<String>, &'static str> {
    let root_dir = remote_attachments_root_dir(data_dir);
    materialize_remote_attachments_in(
        data_dir,
        &root_dir,
        raw_attachments,
        MAX_REMOTE_ATTACHMENTS_TOTAL_BYTES,
    )
}

fn materialize_remote_attachments_in(
    data_dir: &Path,
    root_dir: &Path,
    raw_attachments: &[Value],
    max_total_bytes: u64,
) -> std::result::Result<Vec<String>, &'static str> {
    if raw_attachments.is_empty() {
        return Ok(Vec::new());
    }
    let month_bucket = chrono::Utc::now().format("%Y-%m").to_string();
    let bucket_dir = root_dir.join(month_bucket);

    let mut written_paths: Vec<PathBuf> = Vec::new();
    let mut all_paths: Vec<PathBuf> = Vec::with_capacity(raw_attachments.len());
    for raw in raw_attachments.iter().take(MAX_REMOTE_ATTACHMENTS_PER_MESSAGE) {
        let Some(obj) = raw.as_object() else {
            for p in &written_paths {
                let _ = std::fs::remove_file(p);
            }
            return Err("invalid_attachment");
        };
        let is_uploaded = obj
            .get("kind")
            .and_then(Value::as_str)
            .is_some_and(|k| k == "uploaded_path")
            || (obj.get("path").and_then(Value::as_str).is_some()
                && obj.get("data").and_then(Value::as_str).is_none());
        if is_uploaded {
            let raw_path = match obj.get("path").and_then(Value::as_str) {
                Some(p) => p,
                None => {
                    for p in &written_paths {
                        let _ = std::fs::remove_file(p);
                    }
                    return Err("invalid_attachment");
                }
            };
            match crate::remote_files::validate_uploaded_attachment_path(data_dir, raw_path) {
                Ok(canonical) => {
                    all_paths.push(canonical);
                    continue;
                }
                Err(code) => {
                    for p in &written_paths {
                        let _ = std::fs::remove_file(p);
                    }
                    return Err(code);
                }
            }
        }

        if std::fs::create_dir_all(root_dir).is_err() {
            for p in &written_paths {
                let _ = std::fs::remove_file(p);
            }
            return Err("invalid_attachment");
        }
        set_private_permissions(root_dir, 0o700);
        if std::fs::create_dir_all(&bucket_dir).is_err() {
            for p in &written_paths {
                let _ = std::fs::remove_file(p);
            }
            return Err("invalid_attachment");
        }
        set_private_permissions(&bucket_dir, 0o700);

        let media_type = obj.get("media_type").and_then(Value::as_str).unwrap_or("");
        let encoded = obj.get("data").and_then(Value::as_str).unwrap_or("");
        let decoded = base64::engine::general_purpose::STANDARD
            .decode(encoded)
            .ok();
        let valid_bytes = match decoded {
            Some(bytes)
                if media_type == "image/jpeg"
                    && !bytes.is_empty()
                    && bytes.len() <= MAX_REMOTE_ATTACHMENT_BYTES
                    && bytes.starts_with(&[0xFF, 0xD8, 0xFF]) =>
            {
                bytes
            }
            _ => {
                for p in &written_paths {
                    let _ = std::fs::remove_file(p);
                }
                return Err("invalid_attachment");
            }
        };
        let file_path = bucket_dir.join(format!("{}.jpg", Uuid::new_v4()));
        if std::fs::write(&file_path, &valid_bytes).is_err() {
            let _ = std::fs::remove_file(&file_path);
            for p in &written_paths {
                let _ = std::fs::remove_file(p);
            }
            return Err("invalid_attachment");
        }
        set_private_permissions(&file_path, 0o600);
        written_paths.push(file_path.clone());
        all_paths.push(file_path);
    }

    if !written_paths.is_empty() {
        let preserve: HashSet<PathBuf> = all_paths.iter().cloned().collect();
        crate::remote_files::prune_attachments_dir(root_dir, &preserve, max_total_bytes);
    }

    Ok(all_paths
        .into_iter()
        .map(|p| p.to_string_lossy().to_string())
        .collect())
}

fn append_attachment_lines(text: &str, attachment_paths: &[String]) -> String {
    let trimmed = text.trim();
    if attachment_paths.is_empty() {
        return trimmed.to_string();
    }
    let mut parts: Vec<String> = Vec::with_capacity(attachment_paths.len() + 1);
    if !trimmed.is_empty() {
        parts.push(trimmed.to_string());
    }
    for path in attachment_paths {
        parts.push(crate::remote_files::format_attachment_line(path, None));
    }
    parts.join("\n\n")
}

fn session_pinned_metadata(session: &adeck_daemon_core::Session) -> (bool, Option<String>) {
    let pinned = session
        .reply_target
        .get("pinned")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let pinned_at = if pinned {
        session
            .reply_target
            .get("pinned_at")
            .and_then(Value::as_str)
            .map(ToString::to_string)
    } else {
        None
    };
    (pinned, pinned_at)
}

fn format_bot_topic_event(bus_ev: &adeck_daemon_core::EventRecord) -> Value {
    if bus_ev.payload.get("kind").and_then(Value::as_str) == Some("bot_updated") {
        return bus_ev.payload.clone();
    }
    let conversation_id = bus_ev
        .session_id
        .as_deref()
        .or_else(|| bus_ev.payload.get("conversation_id").and_then(Value::as_str))
        .or_else(|| bus_ev.payload.get("session_id").and_then(Value::as_str))
        .unwrap_or("");
    let run_id = bus_ev
        .payload
        .get("run_id")
        .or_else(|| bus_ev.payload.get("dispatch_id"))
        .and_then(Value::as_str);
    let status = bus_ev
        .payload
        .get("status")
        .and_then(Value::as_str)
        .unwrap_or_else(|| match bus_ev.event_type.as_str() {
            "dispatch.completed" => "final",
            "dispatch.failed" => "failed",
            "dispatch.canceled" => "canceled",
            _ => "running",
        });
    let mut out = json!({
        "kind": "bot_updated",
        "event_type": bus_ev.event_type,
        "conversation_id": conversation_id,
        "status": status,
    });
    if let Some(rid) = run_id {
        out["run_id"] = Value::String(rid.to_string());
    }
    if let Some(content) = bus_ev
        .payload
        .get("content")
        .or_else(|| bus_ev.payload.get("delta"))
        .or_else(|| bus_ev.payload.get("text"))
        .and_then(Value::as_str)
    {
        out["content"] = Value::String(content.to_string());
    }
    out
}

/// Resolves `agents.detail` / `agent_detail_command` natively inside `adeck-daemon`
/// via `adeck-agent-core` for all local sessions (never bouncing to `Adeck.app`),
/// forwarding only remote SSH sessions (`is_remote == true`) whose transcripts live
/// on a remote host unreachable from local disk.
pub(crate) async fn resolve_agent_detail_packet(
    providers: &ProviderRegistry,
    agent_core: &AgentCoreService,
    data_dir: &Path,
    params: &Value,
    explicit_provider_id: Option<&str>,
    is_encrypted_device_rpc: bool,
) -> Value {
    let Some(session_id) = params
        .get("session_id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    else {
        return json!({"ok": false, "error": "invalid_request"});
    };

    let terminal_id = params
        .get("terminal_id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty());

    let mounted = providers.find_mounted_agent(Some(session_id), terminal_id, explicit_provider_id);
    let is_remote = mounted
        .as_ref()
        .and_then(|(agent, _)| agent.get("is_remote").and_then(Value::as_bool))
        .unwrap_or(false);

    if is_remote {
        let mut map = params.as_object().cloned().unwrap_or_default();
        map.insert("type".into(), Value::String("agent_detail_command".into()));
        return providers
            .forward_command_packet(
                "agents",
                map,
                explicit_provider_id,
                Some(session_id),
                terminal_id,
            )
            .await;
    }

    let (mounted_agent, snapshot_revision) = match mounted {
        Some((agent, rev)) => (Some(agent), rev),
        None => (None, providers.aggregated_agent_snapshot().revision),
    };

    let before_turn_index = params
        .get("before_turn_index")
        .and_then(Value::as_i64)
        .and_then(|v| (v >= 0).then_some(v as usize));
    let known_content_signature = if before_turn_index.is_none() {
        params.get("known_content_signature").and_then(Value::as_i64)
    } else {
        None
    };

    let req = LocalAgentDetailRequest {
        session_id: session_id.to_string(),
        source: params
            .get("source")
            .and_then(Value::as_str)
            .map(ToString::to_string),
        cwd: params
            .get("cwd")
            .and_then(Value::as_str)
            .map(ToString::to_string),
        transcript_path: params
            .get("transcript_path")
            .and_then(Value::as_str)
            .map(ToString::to_string),
        max_turns: params
            .get("max_turns")
            .and_then(Value::as_u64)
            .map(|v| v as usize),
        before_turn_index,
        is_encrypted_device_rpc,
    };

    let home_dir = PathBuf::from(std::env::var("HOME").unwrap_or_default());
    match agent_core
        .load_local_agent_detail(
            req,
            mounted_agent,
            snapshot_revision,
            data_dir.to_path_buf(),
            home_dir,
        )
        .await
    {
        Ok(detail) => {
            if let Some(known_sig) = known_content_signature
                && detail.get("content_signature").and_then(Value::as_i64) == Some(known_sig)
            {
                return json!({
                    "type": "agent_detail_result",
                    "ok": true,
                    "detail": {
                        "unchanged": true,
                        "session_id": session_id,
                        "content_signature": known_sig,
                        "snapshot_revision": detail.get("snapshot_revision").cloned().unwrap_or(json!(snapshot_revision)),
                        "total_turns": detail.get("total_turns").cloned().unwrap_or(json!(0)),
                    }
                });
            }
            json!({
                "type": "agent_detail_result",
                "ok": true,
                "detail": detail,
            })
        }
        Err(err) => json!({
            "type": "agent_detail_result",
            "ok": false,
            "error": err.message,
        }),
    }
}

/// Resolves `agents.history` natively inside `adeck-daemon` via `adeck-agent-core`,
/// returning a lightweight metadata index for all historical CLI sessions on this host
/// while excluding AdeckDaemon Bot execution records.
pub(crate) async fn resolve_agent_history_packet(
    agent_core: &AgentCoreService,
    store: &adeck_daemon_core::StateStore,
    data_dir: &Path,
    params: &Value,
) -> Value {
    let req = crate::agent_api::LocalHistoryIndexRequest {
        max_total: params
            .get("max_total")
            .and_then(Value::as_u64)
            .map(|v| v as usize),
        limit_per_dir: params
            .get("limit_per_dir")
            .and_then(Value::as_u64)
            .map(|v| v as usize),
        known_signature: params.get("known_signature").and_then(Value::as_i64),
    };
    let home_dir = PathBuf::from(std::env::var("HOME").unwrap_or_default());
    let exclusion =
        crate::agent_api::BotExecutionExclusionFilter::from_store(store, data_dir, &home_dir);
    match agent_core
        .load_local_history_index(req, home_dir, &exclusion)
        .await
    {
        Ok(history) => json!({
            "type": "agent_history_result",
            "ok": true,
            "history": history,
        }),
        Err(err) => json!({
            "type": "agent_history_result",
            "ok": false,
            "error": err.message,
        }),
    }
}

fn wrap_command_rpc_reply(req_id: &str, res: Value, key: &str) -> Value {
    if res.get("ok").and_then(Value::as_bool) == Some(true) {
        json!({
            "type": "rpc_response",
            "id": req_id,
            "ok": true,
            "data": res.get(key).cloned().unwrap_or(Value::Null),
        })
    } else {
        json!({
            "type": "rpc_response",
            "id": req_id,
            "ok": false,
            "error": res.get("error").and_then(Value::as_str).unwrap_or("command_failed"),
        })
    }
}

fn extract_ice_servers(msg: &Value) -> Vec<String> {
    msg.get("ice_servers")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(ToString::to_string)
                .collect()
        })
        .unwrap_or_default()
}

async fn wait_for_config_or_auth_change(
    auth_events: &mut tokio::sync::broadcast::Receiver<adeck_daemon_core::EventRecord>,
    config_generation: &AtomicU64,
    start_gen: u64,
) {
    loop {
        if config_generation.load(Ordering::SeqCst) != start_gen {
            return;
        }
        match auth_events.recv().await {
            Ok(ev)
                if matches!(
                    ev.event_type.as_str(),
                    "cloud.auth_changed" | "remote.auth_changed" | "remote.config_changed"
                ) =>
            {
                return;
            }
            Ok(_) => continue,
            Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                if config_generation.load(Ordering::SeqCst) != start_gen {
                    return;
                }
                continue;
            }
            Err(tokio::sync::broadcast::error::RecvError::Closed) => {
                std::future::pending::<()>().await;
            }
        }
    }
}

fn http_to_ws_url(base: &str, path: &str) -> Result<String> {
    let trimmed = base.trim().trim_end_matches('/');
    let ws_base = if let Some(rest) = trimmed.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = trimmed.strip_prefix("http://") {
        format!("ws://{rest}")
    } else {
        anyhow::bail!("unsupported server_url scheme: {trimmed}");
    };
    Ok(format!("{ws_base}{path}"))
}

/// Dedicated host-side E2EE v2 splice runner over `/api/ws/relay/{conn_id}`.
#[allow(clippy::too_many_arguments)]
fn spawn_e2ee_splice_host(
    server_url: String,
    relay_path: String,
    token: String,
    device_id: String,
    connection_id: String,
    ticket: String,
    early_e2ee_hello: Option<String>,
    host_keypair: Arc<E2eeKeypair>,
    event_tx: mpsc::Sender<SpliceEvent>,
) -> mpsc::Sender<SpliceOutbound> {
    let (out_tx, mut out_rx) = mpsc::channel::<SpliceOutbound>(256);
    tokio::spawn(async move {
        let res: Result<()> = async {
            let ws_url = http_to_ws_url(&server_url, &relay_path)?;
            let mut request = ws_url.into_client_request()?;
            request.headers_mut().insert(
                "Authorization",
                HeaderValue::from_str(&format!("Bearer {token}"))?,
            );
            let expected_ctx = E2eeV2Context::relay(device_id, connection_id);

            let mut early_session: Option<HostE2eeV2Session> = None;
            let mut early_ready_json: Option<String> = None;
            if let Some(hello_raw) = early_e2ee_hello
                && let Ok(hello) = serde_json::from_str::<E2eeV2Hello>(&hello_raw)
                && let Ok(session) =
                    HostE2eeV2Session::accept_hello(&hello, &host_keypair, &expected_ctx)
            {
                early_ready_json = serde_json::to_string(&session.ready).ok();
                early_session = Some(session);
            }

            let (ws_stream, _) = connect_async(request)
                .await
                .context("failed to open host E2EE splice socket")?;
            let (mut ws_tx, mut ws_rx) = ws_stream.split();

            let mut auth_packet = json!({
                "type": "splice_auth",
                "v": 1,
                "role": "host",
                "ticket": ticket,
            });
            if let Some(ref ready_str) = early_ready_json {
                auth_packet["e2ee_ready"] = Value::String(ready_str.clone());
            }
            ws_tx
                .send(WsMessage::Text(auth_packet.to_string().into()))
                .await?;

            // Wait for `splice_ready`.
            let sr_text = tokio::time::timeout(Duration::from_secs(12), async {
                while let Some(frame) = ws_rx.next().await {
                    if let Ok(WsMessage::Text(t)) = frame {
                        return Ok::<String, anyhow::Error>(t.to_string());
                    }
                }
                anyhow::bail!("splice closed before splice_ready")
            })
            .await??;
            let sr: Value = serde_json::from_str(&sr_text)?;
            if sr.get("type").and_then(Value::as_str) != Some("splice_ready") {
                anyhow::bail!("unexpected splice_ready frame");
            }

            // If no early hello was pre-processed, wait for client's `e2ee_hello`.
            let mut session = match early_session {
                Some(s) => s,
                None => {
                    let hello_text = tokio::time::timeout(Duration::from_secs(12), async {
                        while let Some(frame) = ws_rx.next().await {
                            if let Ok(WsMessage::Text(t)) = frame {
                                return Ok::<String, anyhow::Error>(t.to_string());
                            }
                        }
                        anyhow::bail!("splice closed before e2ee_hello")
                    })
                    .await??;
                    let hello: E2eeV2Hello = serde_json::from_str(&hello_text)?;
                    let s = HostE2eeV2Session::accept_hello(&hello, &host_keypair, &expected_ctx)?;
                    ws_tx
                        .send(WsMessage::Text(serde_json::to_string(&s.ready)?.into()))
                        .await?;
                    s
                }
            };

            // Verify counter-0 `e2ee_confirm` and reply with counter-0 `e2ee_confirmed`.
            let confirm_text = tokio::time::timeout(Duration::from_secs(12), async {
                while let Some(frame) = ws_rx.next().await {
                    if let Ok(WsMessage::Text(t)) = frame {
                        return Ok::<String, anyhow::Error>(t.to_string());
                    }
                }
                anyhow::bail!("splice closed before e2ee_confirm")
            })
            .await??;
            let confirmed_ct = session.verify_confirm_text(&confirm_text)?;
            ws_tx.send(WsMessage::Text(confirmed_ct.into())).await?;
            let _ = event_tx.send(SpliceEvent::Ready).await;

            // Pump encrypted text and binary frames bidirectionally.
            loop {
                tokio::select! {
                    maybe_out = out_rx.recv() => {
                        let Some(outbound) = maybe_out else { break };
                        match outbound {
                            SpliceOutbound::Json(payload) => {
                                let pt = serde_json::to_string(&payload)?;
                                let sealed = session.seal_text(&pt)?;
                                if ws_tx.send(WsMessage::Text(sealed.into())).await.is_err() {
                                    break;
                                }
                            }
                            SpliceOutbound::Binary(bytes) => {
                                let sealed = session.seal_binary(&bytes)?;
                                if ws_tx.send(WsMessage::Binary(sealed.into())).await.is_err() {
                                    break;
                                }
                            }
                        }
                    }
                    incoming = ws_rx.next() => {
                        let Some(frame) = incoming else { break };
                        match frame {
                            Ok(WsMessage::Text(ct)) => {
                                match session.open_text(&ct) {
                                    Ok(pt) => {
                                        if let Ok(val) = serde_json::from_str::<Value>(&pt) {
                                            let _ = event_tx.send(SpliceEvent::Message(val)).await;
                                        }
                                    }
                                    Err(_) => {
                                        if session.exceeded_decrypt_failures() {
                                            anyhow::bail!("too many E2EE decrypt failures");
                                        }
                                    }
                                }
                            }
                            Ok(WsMessage::Binary(raw)) => {
                                match session.open_binary(&raw) {
                                    Ok(pt) => {
                                        if let Ok(val) = serde_json::from_slice::<Value>(&pt) {
                                            let _ = event_tx.send(SpliceEvent::Message(val)).await;
                                        } else {
                                            let _ = event_tx.send(SpliceEvent::Binary(pt)).await;
                                        }
                                    }
                                    Err(_) => {
                                        if session.exceeded_decrypt_failures() {
                                            anyhow::bail!("too many E2EE decrypt failures");
                                        }
                                    }
                                }
                            }
                            Ok(WsMessage::Close(_)) => break,
                            Ok(WsMessage::Ping(p)) => {
                                let _ = ws_tx.send(WsMessage::Pong(p)).await;
                            }
                            Err(err) => return Err(err.into()),
                            _ => {}
                        }
                    }
                }
            }
            let _ = ws_tx.close().await;
            Ok(())
        }
        .await;

        let reason = match res {
            Ok(()) => "closed".to_string(),
            Err(err) => err.to_string(),
        };
        let _ = event_tx.send(SpliceEvent::Closed(reason)).await;
    });
    out_tx
}

/// Maximum JSON byte budget for compact mobile `bots.conversations.snapshot` RPC
/// payloads so Base64-encoded E2EE splice frames stay well below the 2 MiB wire cap.
const MAX_REMOTE_BOT_SNAPSHOT_BYTES: usize = 512 * 1024;
const MAX_SINGLE_REMOTE_BOT_MESSAGE_BYTES: usize = 256 * 1024;

fn truncate_utf8_bytes(input: &str, max_bytes: usize) -> String {
    if input.len() <= max_bytes {
        return input.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !input.is_char_boundary(end) {
        end -= 1;
    }
    let mut out = input[..end].to_string();
    out.push_str("\n\n…");
    out
}

/// Formats Bot messages for mobile E2EE RPCs without desktop-only enrichment
/// (`activities`, `diffs`, `responses`, `usage`) and bounds total serialized size
/// to the newest tail window within `max_bytes`.
fn format_compact_remote_bot_messages(
    messages: &[adeck_daemon_core::Message],
    max_bytes: usize,
) -> Vec<Value> {
    let mut selected: Vec<Value> = Vec::new();
    let mut approx_bytes: usize = 0;

    for (idx, m) in messages.iter().enumerate().rev() {
        let op_id = m
            .metadata
            .get("client_operation_id")
            .cloned()
            .unwrap_or(Value::Null);
        let content = truncate_utf8_bytes(&m.content, MAX_SINGLE_REMOTE_BOT_MESSAGE_BYTES);
        let entry = json!({
            "id": m.id,
            "run_id": m.turn_id,
            "ordinal": idx + 1,
            "role": m.role,
            "content": content,
            "status": "final",
            "revision": 1,
            "operation_id": op_id,
            "created_at": m.created_at.to_rfc3339(),
            "updated_at": m.created_at.to_rfc3339(),
        });
        let entry_bytes = serde_json::to_vec(&entry).map(|v| v.len()).unwrap_or(0) + 1;
        if !selected.is_empty() && approx_bytes + entry_bytes > max_bytes {
            break;
        }
        approx_bytes += entry_bytes;
        selected.push(entry);
    }

    selected.reverse();
    selected
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn converts_http_and_https_to_ws_urls() {
        assert_eq!(
            http_to_ws_url("https://relay.example.com/", "/api/ws/desktop").unwrap(),
            "wss://relay.example.com/api/ws/desktop"
        );
        assert_eq!(
            http_to_ws_url("http://127.0.0.1:5000", "/api/ws/desktop").unwrap(),
            "ws://127.0.0.1:5000/api/ws/desktop"
        );
    }

    #[tokio::test]
    async fn local_agents_detail_serves_natively_without_bouncing_to_provider_while_remote_ssh_forwards()
    {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-remote-host-detail-test-{}-{}",
            std::process::id(),
            Uuid::new_v4()
        ));
        std::fs::create_dir_all(&tmp).unwrap();
        let transcript = tmp.join("local-agy-transcript.jsonl");
        std::fs::write(
            &transcript,
            concat!(
                r#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T10:00:00Z","content":"<USER_REQUEST>\n检查绘本进度\n</USER_REQUEST>"}"#,
                "\n",
                r#"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T10:00:04Z","content":"已完成全部插图。"}"#,
                "\n"
            ),
        )
        .unwrap();

        let store = Arc::new(StateStore::open_in_memory().unwrap());
        let events = EventBus::new(Arc::clone(&store));
        let providers = ProviderRegistry::new(events);
        let agent_core = Arc::new(AgentCoreService::new().unwrap());
        let (tx, mut rx) = mpsc::channel(16);
        let nonce = providers.register_provider(
            "adeck-mac-test".into(),
            "Test Mac".into(),
            "adeck_macos".into(),
            vec!["agents".into()],
            Some(4242),
            tx,
        );
        providers.handle_provider_message(
            "adeck-mac-test",
            &nonce,
            json!({
                "type": "agent_snapshot",
                "agents": [
                    {
                        "id": "local-binding-1",
                        "session_id": "local-binding-1",
                        "terminal_id": "term-local-1",
                        "source": "google-antigravity",
                        "cwd": "/Users/dev/Projects/picture_books",
                        "transcript_path": transcript.to_string_lossy(),
                        "status": "idle",
                        "is_remote": false,
                        "messages": [],
                    },
                    {
                        "id": "remote-binding-1",
                        "session_id": "remote-binding-1",
                        "terminal_id": "term-ssh-1",
                        "source": "claude",
                        "cwd": "/srv/remote-repo",
                        "status": "idle",
                        "is_remote": true,
                        "messages": [],
                    }
                ]
            }),
        );

        // 1. Local session MUST be served directly inside adeck-daemon with ZERO bounce to Adeck.app.
        let local_reply = resolve_agent_detail_packet(
            &providers,
            &agent_core,
            &tmp,
            &json!({
                "session_id": "local-binding-1",
                "terminal_id": "term-local-1",
                "source": "google-antigravity",
                "max_turns": 20,
            }),
            None,
            true,
        )
        .await;
        assert_eq!(local_reply["ok"], true);
        assert_eq!(local_reply["detail"]["total_turns"], 1);
        assert_eq!(local_reply["detail"]["turns"][0]["prompt"], "检查绘本进度");
        assert_eq!(
            local_reply["detail"]["turns"][0]["responses"][0],
            "已完成全部插图。"
        );
        assert!(
            rx.try_recv().is_err(),
            "local agents.detail must NEVER bounce to the mounted Adeck.app provider"
        );

        // 2. Remote SSH session (`is_remote: true`) forwards to the owning provider.
        let providers_bg = Arc::clone(&providers);
        let nonce_bg = nonce.clone();
        let responder = tokio::spawn(async move {
            let cmd = rx.recv().await.expect("remote SSH detail forwarded");
            assert_eq!(cmd["type"], "agent_detail_command");
            let cid = cmd["command_id"].as_str().unwrap().to_string();
            providers_bg.handle_provider_message(
                "adeck-mac-test",
                &nonce_bg,
                json!({
                    "type": "agent_detail_result",
                    "command_id": cid,
                    "ok": true,
                    "detail": {
                        "session_id": "remote-binding-1",
                        "total_turns": 1,
                        "turns": [{"id": "t0", "prompt": "ssh prompt", "responses": ["ssh reply"], "tools": [], "diffs": []}],
                    }
                }),
            );
        });

        let remote_reply = resolve_agent_detail_packet(
            &providers,
            &agent_core,
            &tmp,
            &json!({
                "session_id": "remote-binding-1",
                "terminal_id": "term-ssh-1",
                "source": "claude",
                "max_turns": 20,
            }),
            None,
            true,
        )
        .await;
        assert_eq!(remote_reply["ok"], true, "remote reply: {remote_reply}");
        assert_eq!(remote_reply["detail"]["turns"][0]["prompt"], "ssh prompt");
        responder.await.unwrap();

        providers.unregister_provider("adeck-mac-test", &nonce);
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn local_agents_detail_returns_compact_unchanged_when_known_content_signature_matches() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-remote-host-sig-test-{}-{}",
            std::process::id(),
            Uuid::new_v4()
        ));
        std::fs::create_dir_all(&tmp).unwrap();
        let transcript = tmp.join("sig-transcript.jsonl");
        std::fs::write(
            &transcript,
            concat!(
                r#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-26T10:00:00Z","content":"<USER_REQUEST>\nhello\n</USER_REQUEST>"}"#,
                "\n",
                r#"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-26T10:00:02Z","content":"world"}"#,
                "\n"
            ),
        )
        .unwrap();

        let store = Arc::new(StateStore::open_in_memory().unwrap());
        let events = EventBus::new(Arc::clone(&store));
        let providers = ProviderRegistry::new(events);
        let agent_core = Arc::new(AgentCoreService::new().unwrap());
        let (tx, _rx) = mpsc::channel(4);
        let nonce = providers.register_provider(
            "adeck-sig-test".into(),
            "Test Host".into(),
            "adeck_macos".into(),
            vec!["agents".into()],
            Some(4243),
            tx,
        );
        providers.handle_provider_message(
            "adeck-sig-test",
            &nonce,
            json!({
                "type": "agent_snapshot",
                "agents": [{
                    "id": "sig-binding-1",
                    "session_id": "sig-binding-1",
                    "terminal_id": "term-sig-1",
                    "source": "google-antigravity",
                    "cwd": "/tmp/demo",
                    "transcript_path": transcript.to_string_lossy(),
                    "status": "idle",
                    "is_remote": false,
                    "messages": [],
                }]
            }),
        );

        let initial = resolve_agent_detail_packet(
            &providers,
            &agent_core,
            &tmp,
            &json!({
                "session_id": "sig-binding-1",
                "terminal_id": "term-sig-1",
                "source": "google-antigravity",
                "max_turns": 20,
            }),
            None,
            true,
        )
        .await;
        assert_eq!(initial["ok"], true);
        let sig = initial["detail"]["content_signature"]
            .as_i64()
            .expect("initial detail must include integer content_signature");
        assert_ne!(sig, 0);

        let unchanged = resolve_agent_detail_packet(
            &providers,
            &agent_core,
            &tmp,
            &json!({
                "session_id": "sig-binding-1",
                "terminal_id": "term-sig-1",
                "source": "google-antigravity",
                "max_turns": 20,
                "known_content_signature": sig,
            }),
            None,
            true,
        )
        .await;
        assert_eq!(unchanged["ok"], true);
        assert_eq!(unchanged["detail"]["unchanged"], true);
        assert_eq!(unchanged["detail"]["content_signature"].as_i64(), Some(sig));
        assert!(unchanged["detail"].get("turns").is_none());

        providers.unregister_provider("adeck-sig-test", &nonce);
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn compact_remote_bot_messages_strip_heavy_metadata_and_keep_newest_tail() {
        let now = chrono::Utc::now();
        let make_msg = |i: usize, content: String| adeck_daemon_core::Message {
            id: format!("msg-{i}"),
            session_id: "sess-1".to_string(),
            turn_id: None,
            role: if i % 2 == 0 { "user" } else { "assistant" }.to_string(),
            content,
            metadata: json!({
                "client_operation_id": format!("op-{i}"),
                "activities": vec![json!({"id": "a1", "name": "Bash", "output": "x".repeat(50_000)})],
                "diffs": vec![json!({"id": "d1", "patch": "y".repeat(50_000)})],
                "usage": {"input_tokens": 12345},
            }),
            created_at: now,
        };
        let msgs: Vec<_> = (0..10)
            .map(|i| make_msg(i, format!("message-{i}-{}", "z".repeat(400))))
            .collect();

        // Budget allows only the newest few messages while stripping desktop-only enrichment.
        let compact = format_compact_remote_bot_messages(&msgs, 2_000);
        assert!(!compact.is_empty());
        assert!(compact.len() < msgs.len());
        assert_eq!(compact.last().unwrap()["id"], "msg-9");
        assert_eq!(compact.last().unwrap()["ordinal"], 10);
        assert_eq!(compact.last().unwrap()["operation_id"], "op-9");
        assert!(compact.last().unwrap().get("activities").is_none());
        assert!(compact.last().unwrap().get("diffs").is_none());
        assert!(compact.last().unwrap().get("usage").is_none());
        let wire = serde_json::to_vec(&compact).unwrap();
        assert!(wire.len() <= 2_100);
    }

    #[test]
    fn e2ee_keypair_import_and_config_round_trip() {
        let tmp = std::env::temp_dir().join(format!("adeck-rh-cfg-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).unwrap();

        let kp1 = load_or_create_e2ee_keypair(&tmp).unwrap();
        let kp_import = E2eeKeypair::from_secret_bytes([0x77; 32]);
        assert!(import_e2ee_keypair_if_different(&tmp, &kp_import.secret_key_b64()).unwrap());
        // Importing the identical secret key is a no-op.
        assert!(!import_e2ee_keypair_if_different(&tmp, &kp_import.secret_key_b64()).unwrap());
        let loaded = load_or_create_e2ee_keypair(&tmp).unwrap();
        assert_ne!(kp1.public_key, loaded.public_key);
        assert_eq!(loaded.public_key, kp_import.public_key);

        let cfg = RemoteHostPersistedConfig {
            enabled: false,
            bots_enabled: false,
            device_label: Some("Studio Mac".into()),
            installation_id: Some("113917d4-8533-4fa0-940f-0fb4d4052bba".into()),
        };
        save_remote_host_config(&tmp, &cfg).unwrap();
        let reloaded = load_remote_host_config(&tmp);
        assert!(!reloaded.enabled);
        assert!(!reloaded.bots_enabled);
        assert_eq!(reloaded.device_label.as_deref(), Some("Studio Mac"));
        assert_eq!(
            reloaded.installation_id.as_deref(),
            Some("113917d4-8533-4fa0-940f-0fb4d4052bba")
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn apply_config_migrates_installation_id_and_bumps_generation_for_reconnect() {
        let tmp = std::env::temp_dir().join(format!("adeck-rh-install-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).unwrap();

        let cfg = adeck_daemon_core::EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let ctx = crate::state::AppContext::initialize(cfg).unwrap();
        let mgr = Arc::clone(&ctx.remote_host);
        let events = ctx.events.clone();

        let creds = CloudSessionCredentials {
            server_url: "https://relay.example.com".into(),
            username: "alice".into(),
            user_id: Some("user-1".into()),
            auth_session_id: Some("sess-1".into()),
            token: "tok-1".into(),
            platform: "macos".into(),
            device_id: "sa-mac-old".into(),
            installation_id: Some("58246b3b-7a3c-5c6d-b265-9dd4fb7a6f98".into()),
            device_name: "Alice Mac".into(),
        };
        assert_eq!(
            mgr.effective_installation_id(&creds),
            "58246b3b-7a3c-5c6d-b265-9dd4fb7a6f98"
        );

        let start_gen = mgr.config_generation.load(Ordering::SeqCst);
        let mut rx = events.subscribe();
        let migrated_kp = E2eeKeypair::from_secret_bytes([0x42; 32]);

        // Uppercase macOS UUID must be canonicalized to lowercase RFC 4122 and override cloud.json.
        let status = mgr
            .apply_config(RemoteHostConfigPatch {
                enabled: Some(true),
                bots_enabled: Some(true),
                device_label: None,
                installation_id: Some("113917D4-8533-4FA0-940F-0FB4D4052BBA".into()),
                e2ee_secret_key_b64: Some(migrated_kp.secret_key_b64()),
            })
            .await
            .unwrap();

        assert_eq!(
            status.installation_id.as_deref(),
            Some("113917d4-8533-4fa0-940f-0fb4d4052bba")
        );
        assert_eq!(
            status.host_e2ee_public_key_b64.as_deref(),
            Some(migrated_kp.public_key_b64().as_str())
        );
        assert_eq!(
            mgr.effective_installation_id(&creds),
            "113917d4-8533-4fa0-940f-0fb4d4052bba"
        );
        let gen_after = mgr.config_generation.load(Ordering::SeqCst);
        assert!(gen_after > start_gen);

        // `wait_for_config_or_auth_change` resolves immediately even if the event fired earlier.
        tokio::time::timeout(
            Duration::from_millis(200),
            wait_for_config_or_auth_change(&mut rx, &mgr.config_generation, start_gen),
        )
        .await
        .expect("config generation bump must wake in-flight connection immediately");

        // Re-applying identical installation_id + keypair must be a no-op (no unnecessary reconnect).
        let _ = mgr
            .apply_config(RemoteHostConfigPatch {
                enabled: Some(true),
                bots_enabled: Some(true),
                device_label: None,
                installation_id: Some("113917d4-8533-4fa0-940f-0fb4d4052bba".into()),
                e2ee_secret_key_b64: Some(migrated_kp.secret_key_b64()),
            })
            .await
            .unwrap();
        assert_eq!(mgr.config_generation.load(Ordering::SeqCst), gen_after);

        // Invalid UUID must be rejected cleanly.
        assert!(
            mgr.apply_config(RemoteHostConfigPatch {
                installation_id: Some("not-a-uuid".into()),
                ..Default::default()
            })
            .await
            .is_err()
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn session_pinned_metadata_persists_in_store() {
        let store = StateStore::open_in_memory().unwrap();
        let (session, _) = store
            .resolve_or_create_session(
                "remote:pin-test",
                &[],
                None,
                ChannelKind::MacClient,
                &json!({}),
                Some("Pin Test"),
                None,
                None,
                None,
            )
            .unwrap();
        assert_eq!(session_pinned_metadata(&session), (false, None));

        let pinned = store.update_session_pinned(&session.id, true).unwrap().unwrap();
        let (is_pinned, pinned_at) = session_pinned_metadata(&pinned);
        assert!(is_pinned);
        assert!(pinned_at.is_some());

        let unpinned = store.update_session_pinned(&session.id, false).unwrap().unwrap();
        assert_eq!(session_pinned_metadata(&unpinned), (false, None));
    }

    #[test]
    fn parse_bot_submit_overrides_normalizes_and_sanitizes() {
        let parsed = parse_bot_submit_overrides(&json!({
            "executor": "  codex  ",
            "model": " gpt-5.4 ",
            "reasoning_effort": "extra-high",
            "permission_mode": "accept_edits",
            "workspace_path": " /tmp/project-a ",
        }));
        assert_eq!(parsed.coordinator_cli.as_deref(), Some("codex"));
        assert_eq!(parsed.model.as_deref(), Some("gpt-5.4"));
        assert_eq!(parsed.reasoning_effort.as_deref(), Some("xhigh"));
        assert_eq!(parsed.permission_mode.as_deref(), Some("acceptEdits"));
        assert_eq!(parsed.workspace_path.as_deref(), Some("/tmp/project-a"));

        // `coordinator_cli` takes precedence over `executor` and NUL bytes in workspace are rejected.
        let precedence = parse_bot_submit_overrides(&json!({
            "coordinator_cli": "claude",
            "executor": "codex",
            "workspace_path": "/tmp/bad\0path",
        }));
        assert_eq!(precedence.coordinator_cli.as_deref(), Some("claude"));
        assert!(precedence.workspace_path.is_none());
    }

    #[test]
    fn materialize_remote_attachments_validates_rolls_back_and_formats_prompt() {
        let tmp = std::env::temp_dir().join(format!("adeck-bot-att-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).unwrap();

        let valid_jpeg_b64 = base64::engine::general_purpose::STANDARD
            .encode([0xFFu8, 0xD8, 0xFF, 0xE0, 0x00, 0x10]);
        let invalid_png_b64 = base64::engine::general_purpose::STANDARD
            .encode([0x89u8, 0x50, 0x4E, 0x47]);

        // Valid single JPEG writes file and builds `Attached image:` lines.
        let paths = materialize_remote_attachments_in(
            &tmp,
            &tmp,
            &[json!({
                "filename": "photo.jpg",
                "media_type": "image/jpeg",
                "data": valid_jpeg_b64,
            })],
            10_000,
        )
        .unwrap();
        assert_eq!(paths.len(), 1);
        assert!(Path::new(&paths[0]).exists());
        assert_eq!(
            append_attachment_lines("Inspect this", &paths),
            format!("Inspect this\n\nAttached image: {}", paths[0])
        );
        assert_eq!(
            append_attachment_lines("   ", &paths),
            format!("Attached image: {}", paths[0])
        );

        // Second item invalid -> rolls back first item written in the same batch.
        let before_count = std::fs::read_dir(Path::new(&paths[0]).parent().unwrap())
            .unwrap()
            .count();
        let err = materialize_remote_attachments_in(
            &tmp,
            &tmp,
            &[
                json!({
                    "media_type": "image/jpeg",
                    "data": valid_jpeg_b64,
                }),
                json!({
                    "media_type": "image/jpeg",
                    "data": invalid_png_b64,
                }),
            ],
            10_000,
        );
        assert_eq!(err, Err("invalid_attachment"));
        let after_count = std::fs::read_dir(Path::new(&paths[0]).parent().unwrap())
            .unwrap()
            .count();
        assert_eq!(before_count, after_count);

        // Oversized payload is rejected.
        let oversized = vec![0xFFu8, 0xD8, 0xFF]
            .into_iter()
            .chain(std::iter::repeat_n(0x00u8, MAX_REMOTE_ATTACHMENT_BYTES))
            .collect::<Vec<_>>();
        let oversized_b64 = base64::engine::general_purpose::STANDARD.encode(oversized);
        assert_eq!(
            materialize_remote_attachments_in(
                &tmp,
                &tmp,
                &[json!({
                    "media_type": "image/jpeg",
                    "data": oversized_b64,
                })],
                10_000,
            ),
            Err("invalid_attachment")
        );

        // Pre-uploaded video & file paths inside remote attachments root are resolved
        // cleanly for agents.action while leaving inline JPEGs intact for provider.
        let data_dir = tmp.join(".adeck").join("daemon");
        let att_dir = remote_attachments_root_dir(&data_dir).join("2027-01");
        std::fs::create_dir_all(&att_dir).unwrap();
        let video_path = att_dir.join("clip.mp4");
        let pdf_path = att_dir.join("spec.pdf");
        std::fs::write(&video_path, b"fake mp4").unwrap();
        std::fs::write(&pdf_path, b"%PDF-1.4").unwrap();

        let mut agent_payload = json!({
            "text": "Review these",
            "attachments": [
                {
                    "kind": "uploaded_path",
                    "path": video_path.to_string_lossy(),
                    "filename": "clip.mp4",
                    "media_type": "video/mp4",
                },
                {
                    "kind": "uploaded_path",
                    "path": pdf_path.to_string_lossy(),
                    "filename": "spec.pdf",
                    "media_type": "application/pdf",
                },
                {
                    "filename": "photo.jpg",
                    "media_type": "image/jpeg",
                    "data": valid_jpeg_b64,
                },
            ],
        });
        let resolved =
            resolve_uploaded_attachments_in_agent_payload(&data_dir, &mut agent_payload, "text")
                .unwrap();
        assert_eq!(resolved.len(), 2);
        let text = agent_payload["text"].as_str().unwrap();
        assert!(text.contains("Review these"));
        assert!(text.contains("Attached video: "));
        assert!(text.contains("Attached file: "));
        assert!(agent_payload.get("attachment").is_some());
        assert!(agent_payload.get("attachments").is_none());

        // Path outside attachments root must be rejected.
        let mut bad_payload = json!({
            "text": "hack",
            "attachment": {
                "kind": "uploaded_path",
                "path": "/etc/hosts",
                "media_type": "text/plain",
            },
        });
        assert_eq!(
            resolve_uploaded_attachments_in_agent_payload(&data_dir, &mut bad_payload, "text"),
            Err("invalid_attachment")
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn bot_overview_snapshot_includes_runtime_defaults() {
        let tmp = std::env::temp_dir().join(format!("adeck-bot-ov-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).unwrap();

        let cfg = adeck_daemon_core::EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let ctx = crate::state::AppContext::initialize(cfg).unwrap();
        ctx.store
            .set_runtime_setting("default_coordinator_cli", Some("codex"))
            .unwrap();
        ctx.store
            .set_runtime_setting("default_model", Some("gpt-5.4"))
            .unwrap();
        ctx.store
            .set_runtime_setting("default_reasoning_effort", Some("high"))
            .unwrap();
        ctx.store
            .set_runtime_setting("default_permission_mode", Some("plan"))
            .unwrap();

        let overview = ctx.remote_host.bot_overview_snapshot().await;
        assert_eq!(
            overview["runtime_defaults"]["default_coordinator_cli"],
            "codex"
        );
        assert_eq!(overview["runtime_defaults"]["default_model"], "gpt-5.4");
        assert_eq!(
            overview["runtime_defaults"]["default_reasoning_effort"],
            "high"
        );
        assert_eq!(
            overview["runtime_defaults"]["default_permission_mode"],
            "plan"
        );
        assert!(overview["agents"].is_array());

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
