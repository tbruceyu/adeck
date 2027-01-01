use std::path::PathBuf;

use adeck_gateway::auth::{ControlPlane, UpstreamClient};
use adeck_gateway::hub::RelayHub;
use adeck_gateway::splice::SpliceRegistry;
use adeck_gateway::standalone::{StandaloneConfig, StandaloneStore};
use adeck_gateway::{GatewayState, build_router};
use anyhow::{Context, Result};
use clap::Parser;
use tokio::net::TcpListener;
use tracing::info;
use tracing_subscriber::EnvFilter;

#[derive(Debug, Parser)]
#[command(
    name = "adeck-gateway",
    about = "Event-driven WebSocket signaling and zero-knowledge E2EE splice relay for Adeck"
)]
struct Cli {
    /// Run in self-hosted standalone mode backed by embedded SQLite (no upstream API server required).
    #[arg(long, default_value_t = false)]
    standalone: bool,

    /// Operating mode override ("upstream" or "standalone").
    #[arg(long, env = "GATEWAY_MODE")]
    mode: Option<String>,

    /// TCP address to listen on.
    #[arg(long, env = "GATEWAY_BIND", default_value = "127.0.0.1:5101")]
    bind: String,

    /// Data directory for standalone SQLite storage (`gateway.db`).
    #[arg(long, env = "GATEWAY_DATA_DIR", default_value = "./adeck-gateway-data")]
    data_dir: PathBuf,

    /// Allow new user registration via POST /api/auth/register in standalone mode.
    #[arg(
        long,
        env = "GATEWAY_ALLOW_REGISTRATION",
        default_value_t = true,
        action = clap::ArgAction::Set
    )]
    allow_registration: bool,

    /// Upstream control-plane API base URL (used in upstream mode).
    #[arg(long, env = "UPSTREAM_API_URL", default_value = "http://127.0.0.1:5100")]
    upstream_url: String,

    /// Shared loopback secret for /internal/* endpoints (used in upstream mode).
    #[arg(long, env = "GATEWAY_INTERNAL_SECRET", default_value = "")]
    internal_secret: String,

    /// WebRTC STUN/TURN servers as JSON array or comma-separated list.
    #[arg(
        long,
        env = "ICE_SERVERS",
        default_value = r#"["stun:stun.l.google.com:19302"]"#
    )]
    ice_servers: String,
}

fn parse_ice_servers(raw: &str) -> Vec<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    if let Ok(list) = serde_json::from_str::<Vec<String>>(trimmed) {
        return list;
    }
    trimmed
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .collect()
}

#[tokio::main]
async fn main() -> Result<()> {
    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    tracing_subscriber::fmt().with_env_filter(filter).init();

    let cli = Cli::parse();
    let is_standalone = cli.standalone
        || cli
            .mode
            .as_deref()
            .is_some_and(|m| m.eq_ignore_ascii_case("standalone"));
    let ice_servers = parse_ice_servers(&cli.ice_servers);

    let (control, internal_secret) = if is_standalone {
        let store = StandaloneStore::open(&StandaloneConfig {
            data_dir: cli.data_dir.clone(),
            allow_registration: cli.allow_registration,
        })?;
        info!(
            bind = %cli.bind,
            data_dir = %cli.data_dir.display(),
            allow_registration = cli.allow_registration,
            "adeck-gateway starting in standalone mode"
        );
        (ControlPlane::Standalone(store), String::new())
    } else {
        info!(
            bind = %cli.bind,
            upstream = %cli.upstream_url,
            "adeck-gateway starting in upstream mode"
        );
        (
            ControlPlane::Upstream(UpstreamClient::new(
                cli.upstream_url.clone(),
                cli.internal_secret.clone(),
            )),
            cli.internal_secret,
        )
    };

    let state = GatewayState {
        hub: RelayHub::new(),
        splices: SpliceRegistry::new(),
        control,
        internal_secret,
        ice_servers,
    };

    let listener = TcpListener::bind(&cli.bind)
        .await
        .with_context(|| format!("failed to bind adeck-gateway on {}", cli.bind))?;
    info!(bind = %cli.bind, "adeck-gateway listening");

    axum::serve(listener, build_router(state))
        .with_graceful_shutdown(shutdown_signal())
        .await
        .context("adeck-gateway server exited with error")?;
    Ok(())
}

async fn shutdown_signal() {
    let _ = tokio::signal::ctrl_c().await;
    info!("adeck-gateway shutting down");
}
