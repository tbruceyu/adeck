use std::path::PathBuf;
use std::sync::Arc;

use adeck_agent_core::AgentRegistry;
use adeck_agent_core::session_store::AgentSessionStore;
use adeck_daemon_core::{
    CloudCapabilityStatus, CloudSecretsVaultStatus, CloudSessionCredentials, HubRecycleBinEntry,
    HubSyncConflict, StateStore,
};
use adeck_daemon_runtime::EventBus;
use anyhow::Result;
use axum::Router;

use crate::state::AppContext;

/// Initialization bundle passed to an optional `CloudExtensionFactory` when
/// constructing `AppContext`.
pub struct CloudExtensionInit {
    pub data_dir: PathBuf,
    pub store: Arc<StateStore>,
    pub events: EventBus,
    pub agent_registry: Arc<AgentRegistry>,
    pub agent_session_store: Arc<AgentSessionStore>,
}

/// Factory closure used by binary entrypoints (public `Noop` or private
/// `adeck-daemon-cloud`) to inject an optional Cloud extension at startup.
pub type CloudExtensionFactory =
    Arc<dyn Fn(&CloudExtensionInit) -> Result<Arc<dyn CloudExtension>> + Send + Sync>;

/// Clean extension boundary implemented by optional private Cloud modules.
/// Open-source builds inject `NoopCloudExtension` so the public daemon has
/// zero compile-time or runtime dependency on non-open-source Cloud code.
pub trait CloudExtension: Send + Sync {
    /// Returns true when a real Cloud extension is compiled and active.
    fn is_available(&self) -> bool {
        false
    }

    /// Advertises capabilities supported by this extension.
    fn capabilities(&self) -> CloudCapabilityStatus {
        CloudCapabilityStatus::default()
    }

    /// Starts optional background sync/refresh loops after daemon initialization.
    fn start_background(&self) {}

    /// Triggers an immediate asynchronous sync cycle if configured.
    fn trigger_background_sync(&self) {}

    /// Returns JSON status snapshot for `/v1/cloud/status` and Hub overview.
    fn status_json(&self) -> serde_json::Value {
        serde_json::json!({
            "available": false,
            "configured": false,
        })
    }

    /// Returns active Cloud session credentials (used by `remote_host` when
    /// Cloud Remote Access is active; returns `None` in open-source builds).
    fn session_credentials(&self) -> Option<CloudSessionCredentials> {
        None
    }

    /// Optional status of the client-side E2EE Secrets Vault.
    fn secrets_vault_status(&self) -> CloudSecretsVaultStatus {
        CloudSecretsVaultStatus::default()
    }

    /// Resolves a `${secret:<name>}` placeholder from an unlocked E2EE Secrets
    /// Vault during Restore/Apply. Returns `None` when unavailable or locked so
    /// the open-source Restore engine places `<name>` into the Missing-Secrets
    /// Checklist.
    fn resolve_secret(&self, _name: &str) -> Option<String> {
        None
    }

    /// Lists unresolved 3-way sync conflicts held by the Cloud extension.
    fn list_conflicts(&self) -> Vec<HubSyncConflict> {
        Vec::new()
    }

    /// Lists soft-deleted items retained in the 30-day Cloud Recycle Bin.
    fn list_recycle_bin(&self) -> Vec<HubRecycleBinEntry> {
        Vec::new()
    }

    /// Mounts optional `/v1/cloud/*` routes onto the standard daemon router.
    fn mount_routes(&self) -> Router<AppContext> {
        Router::new()
    }

    /// Mounts optional private `0600` UDS-only routes (such as `/v1/cloud/session`).
    fn mount_uds_routes(&self) -> Router<AppContext> {
        Router::new()
    }
}

/// Default open-source Cloud extension with zero Cloud dependencies or UI.
pub struct NoopCloudExtension;

impl CloudExtension for NoopCloudExtension {}

pub fn noop_cloud_factory() -> CloudExtensionFactory {
    Arc::new(|_| Ok(Arc::new(NoopCloudExtension)))
}
