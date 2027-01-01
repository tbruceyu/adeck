use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock};

use anyhow::Result;
use sha2::{Digest, Sha256};
use adeck_daemon_core::{
    CliAdapterRegistry, DefaultBotModelPlan, DefaultBotsConfig, EngineConfig, PermissionPolicy,
    StateStore, UserEnvironmentProfile, load_default_bots_config, probe_user_environment,
    recommend_default_bot_assignments,
};
use adeck_daemon_runtime::{EventBus, ExecutionBroker, HookWorkerServer, SshInjector, SshManager};

use crate::agent_api::AgentCoreService;
use crate::channels::ChannelRuntime;
use crate::cloud_ext::{CloudExtension, CloudExtensionFactory, CloudExtensionInit, noop_cloud_factory};
use crate::hub::HubManager;
use crate::provider_registry::ProviderRegistry;
use crate::remote_host::RemoteHostManager;

/// Shared application state injected into HTTP/UDS routes and background channel adapters.
#[derive(Clone)]
pub struct AppContext {
    pub config: EngineConfig,
    pub store: Arc<StateStore>,
    pub events: EventBus,
    pub ssh: Arc<SshManager>,
    pub injector: Arc<SshInjector>,
    pub ingress: Arc<HookWorkerServer>,
    pub broker: Arc<ExecutionBroker>,
    pub channels: Arc<ChannelRuntime>,
    pub hub: Arc<HubManager>,
    pub cloud: Arc<dyn CloudExtension>,
    pub providers: Arc<ProviderRegistry>,
    pub remote_host: Arc<RemoteHostManager>,
    pub agent_core: Arc<AgentCoreService>,
    pub tcp_bound_addr: Arc<RwLock<Option<String>>>,
    pub adeck_daemon_bin: String,
    pub binary_sha256: Option<String>,
    pub bridge_control_socket: String,
    pub bridge_base_url: Option<String>,
}

/// Resolve an explicit HTTP bind address into a loopback/routable bridge base URL.
/// Returns `None` for ephemeral (`:0`) or wildcard (`0.0.0.0`, `::`, `*`) binds so
/// callers fall back to `control.sock`.
pub(crate) fn bridge_base_url_from_http_bind(http_bind: Option<&str>) -> Option<String> {
    let bind = http_bind?.trim();
    if bind.is_empty() || bind.chars().any(char::is_whitespace) {
        return None;
    }
    if let Ok(addr) = bind.parse::<std::net::SocketAddr>() {
        if addr.port() == 0 || addr.ip().is_unspecified() {
            return None;
        }
        return Some(format!("http://{addr}"));
    }
    let (host, port_str) = bind.rsplit_once(':')?;
    let port: u16 = port_str.parse().ok()?;
    if port == 0 {
        return None;
    }
    let host = host.trim_start_matches('[').trim_end_matches(']');
    if host.is_empty() || host == "*" || host == "0.0.0.0" || host == "::" || host.contains(':') {
        return None;
    }
    Some(format!("http://{bind}"))
}

/// Compute lowercase hex SHA-256 of a file using bounded streaming chunks so
/// large binaries never allocate a full-file buffer in RAM.
pub fn compute_file_sha256(path: &Path) -> Option<String> {
    let mut file = std::fs::File::open(path).ok()?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Some(hex::encode(hasher.finalize()))
}

impl AppContext {
    pub fn initialize(config: EngineConfig) -> Result<Self> {
        Self::initialize_with_cloud(config, noop_cloud_factory())
    }

    pub fn initialize_with_cloud(
        config: EngineConfig,
        cloud_factory: CloudExtensionFactory,
    ) -> Result<Self> {
        config.ensure_layout()?;
        let store = Arc::new(StateStore::open(&config.db_path())?);
        let runtime_defaults = store.load_runtime_defaults().unwrap_or_default();
        let initial_policy = runtime_defaults
            .permission_policy
            .as_deref()
            .map(PermissionPolicy::from_str_lossy)
            .unwrap_or(config.permission_policy);
        let events = EventBus::with_cache_dir(config.events_cache_dir());
        let adapters = CliAdapterRegistry::load_embedded()?;
        if std::env::var("ADECK_DAEMON_DISABLE_AUTO_MODEL_ASSIGN")
            .ok()
            .as_deref()
            != Some("1")
            && store
                .get_runtime_setting("default_bot_models_assigned_v1")
                .ok()
                .flatten()
                .as_deref()
                != Some("1")
            && let Ok(home) = std::env::var("HOME")
            && !home.trim().is_empty()
        {
            let (defaults_cfg, defaults_source) = load_default_bots_config(Some(&config.data_dir));
            let env_cli = std::env::var("ADECK_DAEMON_COORDINATOR_CLI")
                .ok()
                .filter(|v| !v.trim().is_empty());
            let env_profile = probe_user_environment(
                &defaults_cfg,
                &adapters,
                &runtime_defaults,
                env_cli.as_deref(),
                Path::new(home.trim()),
            );
            let plan = recommend_default_bot_assignments(&defaults_cfg, &env_profile);
            match store.apply_default_bot_model_plan(&plan, false) {
                Ok(updated) if !updated.is_empty() => {
                    tracing::info!(
                        config_source = %defaults_source,
                        updated_bots = ?updated,
                        assignments = ?plan.assignments,
                        "auto-assigned config-driven default models to built-in Bots"
                    );
                }
                Ok(_) => {}
                Err(err) => {
                    tracing::warn!(
                        error = %err,
                        "failed to apply default Bot model assignments"
                    );
                }
            }
        }
        let ssh = Arc::new(SshManager::new(
            Arc::clone(&store),
            events.clone(),
            config.hook_socket_path.clone(),
        ));
        let injector = Arc::new(SshInjector::new(
            config.clone(),
            Arc::clone(&store),
            Arc::clone(&ssh),
        ));
        injector.ensure_local_scripts()?;
        let ingress = HookWorkerServer::new(
            config.hook_socket_path.clone(),
            Arc::clone(&store),
            events.clone(),
            initial_policy,
        );
        ingress.set_permission_mode(runtime_defaults.default_permission_mode.clone());
        let broker = ExecutionBroker::new(
            config.clone(),
            Arc::clone(&store),
            events.clone(),
            adapters,
            Arc::clone(&ssh),
            Arc::clone(&injector),
        );
        // After broker rehydration has had a chance to read any legacy SQLite
        // turn events from a pre-upgrade daemon, purge legacy `events` rows so
        // `state.db` stays compact while new debug events go to Cache ring logs.
        match store.prune_legacy_events() {
            Ok(deleted) if deleted > 0 => {
                tracing::info!(
                    deleted_rows = deleted,
                    "pruned legacy SQLite events rows after migrating debug events to Cache ring log"
                );
            }
            Ok(_) => {}
            Err(err) => {
                tracing::warn!(error = %err, "failed to prune legacy SQLite events rows");
            }
        }

        let current_exe_path = std::env::current_exe().ok();
        let binary_sha256 = current_exe_path
            .as_deref()
            .and_then(compute_file_sha256);
        let adeck_daemon_bin = current_exe_path
            .map(|p| p.to_string_lossy().to_string())
            .unwrap_or_else(|| "adeck-daemon".to_string());
        let bridge_control_socket = config.control_socket_path.to_string_lossy().to_string();
        let bridge_base_url = bridge_base_url_from_http_bind(config.http_bind.as_deref());

        let channels = ChannelRuntime::new(
            Arc::clone(&store),
            events.clone(),
            Arc::clone(&ingress),
            Arc::clone(&broker),
            adeck_daemon_bin.clone(),
            bridge_control_socket.clone(),
            bridge_base_url.clone(),
        );
        let agent_core = Arc::new(AgentCoreService::new()?);
        let hub = Arc::new(HubManager::new(
            config.data_dir.clone(),
            Arc::clone(&store),
            events.clone(),
        ));
        let cloud = cloud_factory(&CloudExtensionInit {
            data_dir: config.data_dir.clone(),
            store: Arc::clone(&store),
            events: events.clone(),
            agent_registry: agent_core.registry(),
            agent_session_store: agent_core.session_store(),
        })?;
        let providers = ProviderRegistry::new(events.clone());
        let remote_host = RemoteHostManager::new(
            config.data_dir.clone(),
            Arc::clone(&store),
            events.clone(),
            Arc::clone(&cloud),
            Arc::clone(&providers),
            Arc::clone(&broker),
            Arc::clone(&ingress),
            Arc::clone(&agent_core),
            adeck_daemon_bin.clone(),
            bridge_control_socket.clone(),
            bridge_base_url.clone(),
        );
        let tcp_bound_addr = Arc::new(RwLock::new(config.http_bind.clone()));

        Ok(Self {
            config,
            store,
            events,
            ssh,
            injector,
            ingress,
            broker,
            channels,
            hub,
            cloud,
            providers,
            remote_host,
            agent_core,
            tcp_bound_addr,
            adeck_daemon_bin,
            binary_sha256,
            bridge_control_socket,
            bridge_base_url,
        })
    }

    pub fn set_tcp_bound_addr(&self, addr: String) {
        if let Ok(mut guard) = self.tcp_bound_addr.write() {
            *guard = Some(addr);
        }
    }

    /// Run a synchronous SQLite `StateStore` operation on Tokio's blocking thread
    /// pool so async HTTP/WebSocket handlers never stall the event loop.
    pub async fn with_store_blocking<F, T>(&self, op: F) -> Result<T>
    where
        F: FnOnce(&StateStore) -> Result<T> + Send + 'static,
        T: Send + 'static,
    {
        let store = Arc::clone(&self.store);
        tokio::task::spawn_blocking(move || op(&store))
            .await
            .map_err(|err| anyhow::anyhow!("blocking store task failed: {err}"))?
    }

    pub fn effective_http_bind(&self) -> Option<String> {
        self.tcp_bound_addr
            .read()
            .ok()
            .and_then(|g| g.clone())
            .or_else(|| self.config.http_bind.clone())
    }

    pub fn shutdown(&self) {
        self.channels.stop_all();
        self.ssh.shutdown_all();
        self.ingress.stop();
    }

    pub async fn stop_session_execution(&self, session_id: &str) -> StopSessionReport {
        stop_session_execution(&self.store, &self.broker, &self.ingress, session_id).await
    }

    /// Canonical set of session IDs currently executing live work in this daemon
    /// (Coordinator CLI turns, in-flight Cron runs, or active worker dispatches).
    pub fn active_running_session_ids(&self) -> std::collections::HashSet<String> {
        active_running_session_ids(&self.store, &self.broker)
    }

    /// Loads the active `default-bots.json` configuration (honoring env and
    /// `<data_dir>/default-bots.json` overrides).
    pub fn load_default_bots_config(&self) -> (DefaultBotsConfig, String) {
        load_default_bots_config(Some(&self.config.data_dir))
    }

    /// Probes the local user environment and computes config-driven,
    /// role-differentiated model recommendations for default Bots.
    pub fn recommend_default_bot_models(
        &self,
    ) -> (String, UserEnvironmentProfile, DefaultBotModelPlan) {
        let (defaults_cfg, defaults_source) = self.load_default_bots_config();
        let runtime_defaults = self.store.load_runtime_defaults().unwrap_or_default();
        let env_cli = std::env::var("ADECK_DAEMON_COORDINATOR_CLI")
            .ok()
            .filter(|v| !v.trim().is_empty());
        let home = std::env::var("HOME")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/tmp"));
        let env_profile = probe_user_environment(
            &defaults_cfg,
            self.broker.adapters(),
            &runtime_defaults,
            env_cli.as_deref(),
            &home,
        );
        let plan = recommend_default_bot_assignments(&defaults_cfg, &env_profile);
        (defaults_source, env_profile, plan)
    }

    /// Applies recommended per-user model assignments to built-in Bots.
    pub fn auto_assign_default_bot_models(
        &self,
        force: bool,
    ) -> Result<(String, UserEnvironmentProfile, DefaultBotModelPlan, Vec<String>)> {
        let (defaults_source, env_profile, plan) = self.recommend_default_bot_models();
        let updated = self.store.apply_default_bot_model_plan(&plan, force)?;
        for bot_id in &updated {
            let _ = self.events.emit(
                "agent.updated",
                None,
                None,
                None,
                serde_json::json!({ "agent_id": bot_id, "name": bot_id }),
            );
        }
        Ok((defaults_source, env_profile, plan, updated))
    }
}

/// Canonical set of session IDs currently running work in `adeck-daemon`
/// (live Coordinator CLI turns, in-flight Cron executions, and active worker
/// dispatches) so HTTP `/v1/sessions` and RemoteHost RPCs report identical
/// running state across macOS, iOS, and Web.
pub fn active_running_session_ids(
    store: &StateStore,
    broker: &ExecutionBroker,
) -> std::collections::HashSet<String> {
    let mut ids = broker.active_running_session_ids();
    if let Ok(dispatches) = store.list_dispatches(None, true, 200) {
        for disp in dispatches {
            ids.insert(disp.session_id);
        }
    }
    ids
}

#[derive(Debug, Clone, Default, serde::Serialize)]
pub struct StopSessionReport {
    pub stopped_turn: bool,
    pub stopped_dispatches: usize,
    pub dismissed_attentions: usize,
}

impl StopSessionReport {
    pub fn any_stopped(&self) -> bool {
        self.stopped_turn || self.stopped_dispatches > 0 || self.dismissed_attentions > 0
    }
}

/// Atomically stop all active work belonging to `session_id`:
/// 1. Dismiss/deny open blocking attentions (permission prompts / worker asks)
/// 2. Cancel all active Coordinator CLI turns (Mac, Cron, Feishu, WeChat, Mobile/Remote, CLI)
/// 3. Stop all active local/SSH worker dispatches belonging to the session
pub async fn stop_session_execution(
    store: &StateStore,
    broker: &ExecutionBroker,
    ingress: &HookWorkerServer,
    session_id: &str,
) -> StopSessionReport {
    let trimmed = session_id.trim();
    if trimmed.is_empty() {
        return StopSessionReport::default();
    }

    let mut report = StopSessionReport::default();
    let active_dispatches = store
        .list_dispatches(Some(trimmed), true, 100)
        .unwrap_or_default();
    let dispatch_ids: std::collections::HashSet<String> =
        active_dispatches.iter().map(|d| d.id.clone()).collect();

    if let Ok(open_attentions) = store.list_attentions(true) {
        for att in open_attentions {
            let matches_session = att.session_id.as_deref() == Some(trimmed);
            let matches_dispatch = att
                .dispatch_id
                .as_deref()
                .is_some_and(|did| dispatch_ids.contains(did));
            if (matches_session || matches_dispatch)
                && ingress
                    .resolve_attention(
                        &att.id,
                        adeck_daemon_core::AttentionState::Dismissed,
                        serde_json::json!({
                            "decision": "deny",
                            "answer": "deny",
                            "reason": "stopped_by_user",
                        }),
                    )
                    .is_ok()
            {
                report.dismissed_attentions += 1;
            }
        }
    }

    report.stopped_turn = broker.stop_session_turn(trimmed);

    for disp in active_dispatches {
        if broker.stop(&disp.id).await.unwrap_or(false) {
            report.stopped_dispatches += 1;
        }
    }

    report
}

#[cfg(test)]
mod tests {
    use super::bridge_base_url_from_http_bind;

    #[test]
    fn bridge_base_url_rejects_ephemeral_and_wildcard_binds() {
        assert_eq!(bridge_base_url_from_http_bind(None), None);
        assert_eq!(bridge_base_url_from_http_bind(Some("")), None);
        assert_eq!(bridge_base_url_from_http_bind(Some("   ")), None);

        // Ephemeral ports must fall back to control.sock.
        assert_eq!(bridge_base_url_from_http_bind(Some("127.0.0.1:0")), None);
        assert_eq!(bridge_base_url_from_http_bind(Some("[::1]:0")), None);
        assert_eq!(bridge_base_url_from_http_bind(Some("localhost:0")), None);
        assert_eq!(bridge_base_url_from_http_bind(Some(":0")), None);

        // Wildcard hosts must fall back to control.sock.
        assert_eq!(bridge_base_url_from_http_bind(Some("0.0.0.0:8787")), None);
        assert_eq!(bridge_base_url_from_http_bind(Some("0.0.0.0:0")), None);
        assert_eq!(bridge_base_url_from_http_bind(Some("[::]:8787")), None);
        assert_eq!(bridge_base_url_from_http_bind(Some("[::]:0")), None);
        assert_eq!(bridge_base_url_from_http_bind(Some(":::8787")), None);
        assert_eq!(bridge_base_url_from_http_bind(Some("*:8787")), None);

        // Concrete loopback / host binds produce an HTTP base URL.
        assert_eq!(
            bridge_base_url_from_http_bind(Some("127.0.0.1:8787")),
            Some("http://127.0.0.1:8787".to_string())
        );
        assert_eq!(
            bridge_base_url_from_http_bind(Some(" 127.0.0.1:8787 ")),
            Some("http://127.0.0.1:8787".to_string())
        );
        assert_eq!(
            bridge_base_url_from_http_bind(Some("[::1]:8787")),
            Some("http://[::1]:8787".to_string())
        );
        assert_eq!(
            bridge_base_url_from_http_bind(Some("localhost:8787")),
            Some("http://localhost:8787".to_string())
        );
    }
}
