use std::io::IsTerminal;
use std::path::PathBuf;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use clap::{CommandFactory, Parser, Subcommand, ValueEnum};
use adeck_daemon_core::{
    CronMode, CronScheduleKind, EngineConfig, ExecutionSurface, InjectMode, PermissionPolicy,
    WorktreePolicy,
};
use tokio::net::{TcpListener, UnixListener};
use tracing::info;
use tracing_subscriber::EnvFilter;

use crate::api;
use crate::channels::feishu_cli::FeishuCliConfig;
use crate::channels::wechat_claw;
use crate::cloud_ext::CloudExtensionFactory;
use crate::hook_bridge;
use crate::service;
use crate::state::AppContext;

const AGENT_FIRST_HELP_FOOTER: &str = "\
RECOMMENDED WORKFLOW (AGENT-FIRST):
  AdeckDaemon is designed to be operated and configured by your AI Agent
  (Claude Code, Codex, OpenCode, Cursor, or Adeck Mac) rather than memorizing flags.
  All subcommands emit structured JSON by default (NDJSON for streaming commands) so
  Agents can inspect state, act, and self-correct without brittle text scraping.
  Run `adeck-daemon schema` to get the full machine-readable command & workflow spec.

  Try telling your Agent in natural language:
    \"Check adeck-daemon status and bind my Feishu / WeChat bot\"
    \"Add my remote devbox SSH target to adeck-daemon and inject hooks\"
    \"Create a daily 9am cron task in adeck-daemon to summarize repo updates\"

COMMON CLI COMMANDS:
  adeck-daemon status [--text]      Check daemon health, channels, targets, dispatches (JSON default)
  adeck-daemon schema               Dump full machine-readable CLI schema & Agent recipes
  adeck-daemon start | stop | restart
                                  Manage background daemon lifecycle
  adeck-daemon logs [-n 80] [-f]    Inspect daemon logs (JSON / NDJSON)
  adeck-daemon doctor               Check environment, daemon health & installed CLI agents
  adeck-daemon ask \"<prompt>\"       Send a one-shot prompt to AdeckDaemon
  adeck-daemon events [--limit N]   Stream live daemon events as NDJSON";

#[derive(Debug, Clone, Copy, PartialEq, Eq, ValueEnum)]
enum OutputFormat {
    /// Structured JSON (default for all subcommands and non-TTY bare invocations)
    Json,
    /// Human-readable text summary
    Text,
}

#[derive(Parser)]
#[command(
    name = "adeck-daemon",
    version,
    about = "Standalone lightweight Rust Agent orchestration engine (SSH Inject 2.0 + AdeckDaemon + Multi-Bot)",
    after_long_help = AGENT_FIRST_HELP_FOOTER
)]
struct Cli {
    /// Optional HTTP API URL override for remote or explicitly bound TCP daemons.
    /// Defaults to the local Unix domain socket (`~/.adeck/daemon/control.sock`).
    #[arg(long, env = "ADECK_DAEMON_API_URL", global = true)]
    api_url: Option<String>,

    /// Optional Unix domain socket path override for client subcommands
    #[arg(long, env = "ADECK_DAEMON_CONTROL_SOCKET", global = true)]
    control_socket: Option<String>,

    /// Output format: json (default, Agent-friendly) or text (human-readable)
    #[arg(long, value_enum, global = true)]
    format: Option<OutputFormat>,

    /// Shorthand for --format json
    #[arg(long, global = true, conflicts_with = "text")]
    json: bool,

    /// Shorthand for --format text
    #[arg(long, global = true, conflicts_with = "json")]
    text: bool,

    #[command(subcommand)]
    command: Option<Commands>,
}

impl Cli {
    fn resolved_endpoint(&self) -> String {
        if let Some(ref url) = self.api_url
            && !url.trim().is_empty()
        {
            return url.trim().to_string();
        }
        if let Some(ref sock) = self.control_socket
            && !sock.trim().is_empty()
        {
            return format!("unix://{}", sock.trim());
        }
        let cfg = EngineConfig::from_env();
        format!("unix://{}", cfg.control_socket_path.display())
    }

    fn effective_format(&self, is_bare: bool) -> OutputFormat {
        if self.json {
            return OutputFormat::Json;
        }
        if self.text {
            return OutputFormat::Text;
        }
        if let Some(fmt) = self.format {
            return fmt;
        }
        if is_bare && std::io::stdout().is_terminal() {
            OutputFormat::Text
        } else {
            OutputFormat::Json
        }
    }
}

#[derive(Subcommand)]
enum Commands {
    /// Show live daemon status, channels, targets, active dispatches, and approvals
    #[command(visible_aliases = ["st", "health"])]
    Status,
    /// Dump complete machine-readable CLI schema and Agent configuration recipes
    #[command(visible_aliases = ["guide", "spec"])]
    Schema,
    /// Start the AdeckDaemon daemon in the background and wait until healthy
    Start {
        /// HTTP listen address (overrides ADECK_DAEMON_HTTP_BIND)
        #[arg(long)]
        http_bind: Option<String>,
        /// Permission approval policy: ask | auto_allow_read | auto_allow_all
        #[arg(long)]
        permission_policy: Option<String>,
    },
    /// Stop the running AdeckDaemon daemon gracefully
    Stop,
    /// Restart the AdeckDaemon daemon in the background
    Restart {
        /// HTTP listen address (overrides ADECK_DAEMON_HTTP_BIND)
        #[arg(long)]
        http_bind: Option<String>,
        /// Permission approval policy: ask | auto_allow_read | auto_allow_all
        #[arg(long)]
        permission_policy: Option<String>,
    },
    /// Inspect AdeckDaemon daemon logs
    Logs {
        /// Number of trailing lines to show
        #[arg(short = 'n', long, default_value_t = 80)]
        lines: usize,
        /// Follow log output continuously (NDJSON in json mode)
        #[arg(short = 'f', long)]
        follow: bool,
        /// Read stderr log instead of stdout log
        #[arg(long)]
        err: bool,
    },
    /// Send a quick one-shot prompt to AdeckDaemon (auto-creates a CLI session if needed)
    Ask {
        /// Prompt text to send to AdeckDaemon
        prompt: String,
        /// Reuse an existing session ID instead of creating a new CLI session
        #[arg(long)]
        session: Option<String>,
        /// Logical agent role ID (e.g. assistant, coder, custom)
        #[arg(long)]
        agent: Option<String>,
        /// Coordinator CLI backend override (e.g. claude, codex, opencode)
        #[arg(long)]
        cli: Option<String>,
        /// Model override
        #[arg(long)]
        model: Option<String>,
        /// Workspace path (defaults to current working directory)
        #[arg(long)]
        workspace: Option<String>,
    },
    /// Stream live Server-Sent Events (SSE) from the running daemon as NDJSON
    Events {
        /// Replay events after this sequence number
        #[arg(long, default_value_t = 0)]
        since: i64,
        /// Stop after emitting N events (useful for Agents sampling recent events)
        #[arg(long)]
        limit: Option<usize>,
    },
    /// Start the AdeckDaemon daemon in the foreground (UDS control socket + HTTP/SSE + Hook UDS + Bot channels)
    Serve {
        /// HTTP listen address (overrides ADECK_DAEMON_HTTP_BIND)
        #[arg(long)]
        http_bind: Option<String>,
        /// Permission approval policy: ask | auto_allow_read | auto_allow_all
        #[arg(long)]
        permission_policy: Option<String>,
    },
    /// Inspect local environment, installed CLI Agents, and daemon paths
    Doctor,
    /// Inspect runtime daemon configuration (paths, sockets, policies)
    Config {
        #[command(subcommand)]
        action: ConfigAction,
    },
    /// Export or import portable AI assets (agents, memories, targets, channels, cron)
    Sync {
        #[command(subcommand)]
        action: SyncAction,
    },
    /// Manage local CLI Agent health, Skills/Rules/MCP assets, snapshots, and Transcript whitelist
    Hub {
        #[command(subcommand)]
        action: HubAction,
    },
    /// Manage portable AI config assets (rules, skills, MCP definitions, preferences)
    ConfigAsset {
        #[command(subcommand)]
        action: ConfigAssetAction,
    },
    /// Install or remove background service (macOS LaunchAgent / Linux systemd user unit)
    Daemon {
        #[arg(long)]
        remove: bool,
    },
    /// Manage local and SSH execution targets (probe, inject, uninject, connect)
    Target {
        #[command(subcommand)]
        action: TargetAction,
    },
    /// Manage isolated sessions and send Coordinator turns
    Session {
        #[command(subcommand)]
        action: SessionAction,
    },
    /// Dispatch and control individual worker agents
    Dispatch {
        #[command(subcommand)]
        action: DispatchAction,
    },
    /// View and resolve blocking approvals / worker questions
    Attention {
        #[command(subcommand)]
        action: AttentionAction,
    },
    /// Bind and manage independent Bot channels (WeChat Claw, Feishu CLI)
    Channel {
        #[command(subcommand)]
        action: ChannelAction,
    },
    /// Manage logical Agent role profiles (assistant, coder, custom)
    Agent {
        #[command(subcommand)]
        action: AgentAction,
    },
    /// Manage long-term durable memories and FTS5 recall
    Memory {
        #[command(subcommand)]
        action: MemoryAction,
    },
    /// Proactively list channels and send outbound Bot messages
    Bot {
        #[command(subcommand)]
        action: BotAction,
    },
    /// Manage recurring scheduled tasks and one-shot reminders (Cron v2)
    Cron {
        #[command(subcommand)]
        action: CronAction,
    },
    /// Connect this headless daemon to a self-hosted Standalone gateway (`adeck-gateway --standalone`)
    Remote {
        #[command(subcommand)]
        action: RemoteAction,
    },
    /// Projected Bridge wrapper invoked by Coordinator CLI Agents
    Bridge {
        tool: String,
        #[arg(long, default_value = "{}")]
        payload: String,
    },
    /// Synchronous local CLI hook transport (multi-call entrypoint for `~/.adeck/adeck-bridge`)
    HookBridge {
        /// Hook source CLI (e.g. claude, codex, cursor, gemini, agy)
        #[arg(long)]
        source: Option<String>,
        /// Explicit hook event name override
        #[arg(long)]
        event: Option<String>,
    },
}

#[derive(Subcommand)]
enum RemoteAction {
    /// Sign in to a self-hosted `adeck-gateway --standalone` server and connect this host
    Login {
        /// Standalone relay URL (e.g. https://relay.example.com)
        #[arg(long)]
        server: String,
        /// Account username on the standalone server
        #[arg(long)]
        username: String,
        /// Password (prefer omitting this flag or using --password-stdin to avoid shell history)
        #[arg(long)]
        password: Option<String>,
        /// Read password from stdin (one line)
        #[arg(long, default_value_t = false)]
        password_stdin: bool,
        /// Register the account before logging in (requires registration enabled on gateway)
        #[arg(long, default_value_t = false)]
        register: bool,
        /// Optional human-readable device name shown in mobile/web clients
        #[arg(long)]
        device_name: Option<String>,
    },
    /// Clear saved standalone remote credentials and disconnect this host
    Logout,
    /// Show saved standalone remote account and live connection state
    Status,
}

#[derive(Subcommand)]
enum TargetAction {
    List,
    Add {
        name: String,
        #[arg(long)]
        host: String,
        #[arg(long)]
        user: Option<String>,
        #[arg(long)]
        port: Option<u16>,
        #[arg(long)]
        identity_file: Option<String>,
        #[arg(long)]
        auth_socket: Option<String>,
        #[arg(long, default_value = "both")]
        inject_mode: String,
        #[arg(long)]
        auto_connect: bool,
    },
    Probe {
        target: String,
    },
    Inject {
        target: String,
        /// Also patch host-wide global CLI configs for passive observation
        #[arg(long)]
        global: bool,
    },
    Uninject {
        target: String,
    },
    Connect {
        target: String,
    },
    Disconnect {
        target: String,
    },
    /// Ping the reverse Unix socket tunnel end-to-end from the target host
    TestTunnel {
        target: String,
    },
    Passive {
        #[arg(long)]
        target: Option<String>,
    },
    Delete {
        target: String,
    },
}

#[derive(Subcommand)]
enum ConfigAction {
    /// Show active daemon configuration and local CLI capabilities
    Show,
}

#[derive(Subcommand)]
enum SyncAction {
    /// Export all portable AI assets (agents, memories, targets, channels, cron) as JSON
    Export {
        /// Write snapshot JSON to a file path instead of stdout
        #[arg(long)]
        output: Option<String>,
        /// Include raw channel secret tokens (redacted by default)
        #[arg(long)]
        include_secrets: bool,
    },
    /// Import a portable AI asset snapshot JSON file into the running daemon
    Import {
        /// Path to snapshot JSON file exported by `adeck-daemon sync export`
        path: String,
    },
}

#[derive(Subcommand)]
enum HubAction {
    /// Show Adeck Hub summary (installed CLIs, hooks health, assets, snapshots, whitelist)
    Overview,
    /// Inspect health, versions, hooks, and config anomalies across all 7 primary CLI Agents
    Health,
    /// Run a strictly read-only discovery scan for local Skills, Rules, Commands, and MCP servers
    Discover,
    /// List rolling local pre-write backup snapshots
    Snapshots,
    /// Inspect local Transcript whitelist policy and project directories
    Whitelist,
}

#[derive(Subcommand)]
enum ConfigAssetAction {
    List {
        #[arg(long)]
        kind: Option<String>,
    },
    Add {
        /// Kind: rule | skill | mcp | preference
        #[arg(long)]
        kind: String,
        #[arg(long)]
        slug: String,
        #[arg(long)]
        title: Option<String>,
        #[arg(long, default_value = "")]
        description: String,
        /// JSON payload (e.g. '{"markdown":"..."}')
        #[arg(long, default_value = "{}")]
        payload_json: String,
    },
    Delete {
        id: String,
    },
}

#[derive(Subcommand)]
enum SessionAction {
    List,
    New {
        #[arg(long)]
        title: Option<String>,
        #[arg(long)]
        agent: Option<String>,
        #[arg(long)]
        workspace: Option<String>,
        #[arg(long)]
        executor: Option<String>,
    },
    Messages {
        session_id: String,
    },
    Search {
        query: String,
        #[arg(long, default_value_t = 15)]
        limit: usize,
    },
    Ask {
        session_id: String,
        prompt: String,
        #[arg(long)]
        agent: Option<String>,
        #[arg(long)]
        cli: Option<String>,
        #[arg(long)]
        model: Option<String>,
    },
}

#[derive(Subcommand)]
enum DispatchAction {
    List {
        #[arg(long)]
        active_only: bool,
    },
    Start {
        #[arg(long)]
        session_id: String,
        #[arg(long, default_value = "local")]
        target: String,
        #[arg(long, default_value = "claude")]
        executor: String,
        #[arg(long)]
        model: Option<String>,
        #[arg(long, default_value = "headless")]
        surface: String,
        #[arg(long)]
        workspace: String,
        #[arg(long, default_value = "auto")]
        worktree: String,
        #[arg(long)]
        prompt: String,
    },
    Inspect {
        dispatch_id: String,
    },
    Steer {
        dispatch_id: String,
        message: String,
    },
    Followup {
        dispatch_id: String,
        prompt: String,
    },
    Stop {
        dispatch_id: String,
    },
    Attach {
        dispatch_id: String,
    },
}

#[derive(Subcommand)]
enum AttentionAction {
    List {
        #[arg(long)]
        all: bool,
    },
    Resolve {
        attention_id: String,
        #[arg(long, default_value = "allow")]
        decision: String,
        #[arg(long)]
        answer: Option<String>,
    },
}

#[derive(Subcommand)]
enum ChannelAction {
    List,
    /// Bind a fresh Feishu CLI (`lark-cli`) bot profile
    AddFeishu {
        #[arg(long)]
        name: String,
        #[arg(long, default_value = "default")]
        profile: String,
        #[arg(long, default_value = "lark-cli")]
        cli_path: String,
        #[arg(long, default_value = "feishu")]
        brand: String,
        #[arg(long)]
        bot_open_id: Option<String>,
        #[arg(long)]
        default_chat_id: Option<String>,
        #[arg(long)]
        agent: Option<String>,
        #[arg(long)]
        default_executor: Option<String>,
    },
    /// Bind a fresh WeChat Claw (iLink) bot via QR scan (use --no-wait for non-blocking Agent flow)
    LoginWechat {
        #[arg(long)]
        name: String,
        #[arg(long)]
        base_url: Option<String>,
        #[arg(long)]
        agent: Option<String>,
        #[arg(long)]
        default_executor: Option<String>,
        /// Return QR payload immediately without blocking (then poll with `channel poll-wechat`)
        #[arg(long)]
        no_wait: bool,
    },
    /// Poll a pending WeChat Claw QR binding started with `channel login-wechat --no-wait`
    PollWechat {
        #[arg(long)]
        channel: String,
        #[arg(long)]
        base_url: String,
        #[arg(long)]
        qrcode: String,
    },
    /// Register an outbound Webhook channel (Feishu/Slack/custom HTTP POST)
    AddWebhook {
        #[arg(long)]
        name: String,
        #[arg(long)]
        url: String,
        #[arg(long)]
        agent: Option<String>,
    },
    /// Enable an existing Bot channel and start its adapter
    Enable {
        channel: String,
    },
    /// Disable an existing Bot channel and stop its adapter
    Disable {
        channel: String,
    },
    Delete {
        channel: String,
    },
}

#[derive(Subcommand)]
enum AgentAction {
    List,
    Show {
        agent: String,
    },
    #[command(alias = "create")]
    Add {
        name: String,
        #[arg(long)]
        title: Option<String>,
        #[arg(long, alias = "desc", default_value = "")]
        description: String,
        #[arg(long, alias = "prompt")]
        system_prompt: Option<String>,
        #[arg(long, alias = "prompt-file")]
        system_prompt_file: Option<PathBuf>,
        #[arg(long, default_value = "")]
        soul: String,
        #[arg(long)]
        target: Option<String>,
        #[arg(long)]
        executor: Option<String>,
        #[arg(long)]
        model: Option<String>,
        #[arg(long, alias = "reasoning-effort")]
        effort: Option<String>,
        #[arg(long, alias = "mode")]
        permission_mode: Option<String>,
        #[arg(long, alias = "cwd")]
        workspace: Option<String>,
        /// JSON array of structured delegation rules (e.g. [{"target_bot_id":"coder","when":"..."}])
        #[arg(long)]
        delegation_rules: Option<String>,
        #[arg(long)]
        disabled: bool,
    },
    #[command(alias = "edit")]
    Update {
        agent: String,
        #[arg(long)]
        title: Option<String>,
        #[arg(long, alias = "desc")]
        description: Option<String>,
        #[arg(long, alias = "prompt")]
        system_prompt: Option<String>,
        #[arg(long, alias = "prompt-file")]
        system_prompt_file: Option<PathBuf>,
        #[arg(long)]
        soul: Option<String>,
        #[arg(long)]
        target: Option<String>,
        #[arg(long)]
        executor: Option<String>,
        #[arg(long)]
        model: Option<String>,
        #[arg(long, alias = "reasoning-effort")]
        effort: Option<String>,
        #[arg(long, alias = "mode")]
        permission_mode: Option<String>,
        #[arg(long, alias = "cwd")]
        workspace: Option<String>,
        /// JSON array of structured delegation rules to replace existing rules
        #[arg(long)]
        delegation_rules: Option<String>,
        #[arg(long)]
        enable: bool,
        #[arg(long)]
        disable: bool,
        #[arg(long)]
        clear_executor: bool,
        #[arg(long)]
        clear_model: bool,
        #[arg(long)]
        clear_effort: bool,
        #[arg(long, alias = "clear-mode")]
        clear_permission_mode: bool,
        #[arg(long)]
        clear_workspace: bool,
        #[arg(long)]
        clear_delegation_rules: bool,
    },
    #[command(alias = "rm")]
    Delete {
        agent: String,
    },
    /// Show the active declarative default-bots.json configuration and override source
    DefaultConfig,
    /// Inspect or apply per-user recommended models for default Bots
    RecommendModels {
        /// Apply the recommended models to built-in Assistant and Coder Bots
        #[arg(long)]
        apply: bool,
        /// Overwrite existing per-Bot executor/model settings when used with --apply
        #[arg(long)]
        force: bool,
    },
}

#[derive(Subcommand)]
enum MemoryAction {
    List {
        #[arg(long)]
        agent: Option<String>,
        #[arg(long, default_value_t = 30)]
        limit: usize,
    },
    Add {
        summary: String,
        #[arg(long)]
        content: Option<String>,
        #[arg(long, default_value = "global")]
        scope: String,
        #[arg(long)]
        agent: Option<String>,
        #[arg(long, default_value = "context")]
        layer: String,
    },
    Search {
        query: String,
        #[arg(long)]
        agent: Option<String>,
        #[arg(long, default_value_t = 15)]
        limit: usize,
    },
    Approve {
        id: String,
    },
    Pin {
        id: String,
        #[arg(long, default_value_t = true)]
        pinned: bool,
    },
    Delete {
        id: String,
    },
}

#[derive(Subcommand)]
enum BotAction {
    List,
    Send {
        #[arg(long)]
        channel: String,
        #[arg(long)]
        target: Option<String>,
        #[arg(long, default_value = "group")]
        target_type: String,
        #[arg(long)]
        text: String,
    },
}

#[derive(Subcommand)]
enum CronAction {
    List {
        /// Filter scheduled tasks bound to a specific Bot ID
        #[arg(long)]
        agent: Option<String>,
    },
    Add {
        name: String,
        /// Schedule kind: interval | cron | once
        #[arg(long)]
        schedule_kind: Option<String>,
        #[arg(long, default_value_t = 3600)]
        interval_secs: u64,
        /// Standard 5-field cron expression (e.g. "0 9 * * 1-5")
        #[arg(long)]
        cron_expr: Option<String>,
        /// One-shot RFC3339 fire timestamp (e.g. "2026-12-17T18:00:00+08:00")
        #[arg(long)]
        run_at: Option<String>,
        #[arg(long, default_value = "local")]
        timezone: String,
        #[arg(long)]
        delete_after_run: bool,
        #[arg(long, default_value_t = 1)]
        retry: u32,
        #[arg(long, default_value = "coordinator")]
        mode: String,
        /// Bound Bot ID (defaults to "assistant" and inherits Bot defaults)
        #[arg(long)]
        agent: Option<String>,
        #[arg(long)]
        target: Option<String>,
        #[arg(long)]
        executor: Option<String>,
        #[arg(long)]
        workspace: Option<String>,
        #[arg(long)]
        prompt: String,
        #[arg(long)]
        deliver_channel: Option<String>,
        #[arg(long)]
        deliver_target: Option<String>,
        #[arg(long)]
        deliver_target_type: Option<String>,
    },
    Run {
        job: String,
    },
    Runs {
        job: String,
    },
    Toggle {
        job: String,
        #[arg(long)]
        enabled: bool,
    },
    Delete {
        job: String,
    },
}

pub fn run_entrypoint_with_cloud(cloud_factory: CloudExtensionFactory) {
    let raw_args: Vec<String> = std::env::args().collect();
    if hook_bridge::is_bridge_invocation(&raw_args) {
        std::process::exit(hook_bridge::run(&raw_args));
    }

    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("failed to initialize tokio runtime");
    rt.block_on(async_main(cloud_factory));
}

async fn async_main(cloud_factory: CloudExtensionFactory) {
    let cli = Cli::parse();
    let is_serve = matches!(cli.command, Some(Commands::Serve { .. }));
    let default_filter = if is_serve { "info" } else { "warn" };

    // Always write logs to stderr so stdout remains clean structured JSON/NDJSON for Agents.
    tracing_subscriber::fmt()
        .with_writer(std::io::stderr)
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new(default_filter)),
        )
        .with_target(false)
        .init();

    let format = cli.effective_format(cli.command.is_none());
    if let Err(err) = dispatch_cli(cli, format, cloud_factory).await {
        emit_cli_error(&err, format);
        std::process::exit(1);
    }
}

async fn dispatch_cli(
    cli: Cli,
    format: OutputFormat,
    cloud_factory: CloudExtensionFactory,
) -> Result<()> {
    let as_json = format == OutputFormat::Json;
    let endpoint = cli.resolved_endpoint();
    let Some(command) = cli.command else {
        return run_bare_welcome(&endpoint, as_json).await;
    };

    match command {
        Commands::Status => run_status(&endpoint, as_json).await,
        Commands::Schema => run_schema(),
        Commands::Start {
            http_bind,
            permission_policy,
        } => {
            let out = start_daemon_inner(&endpoint, http_bind, permission_policy).await?;
            emit_output(&out, as_json, |v| {
                let pid = v["pid"].as_u64().unwrap_or(0);
                let target = v["endpoint"].as_str().unwrap_or(&endpoint);
                if v["already_running"].as_bool() == Some(true) {
                    format!("AdeckDaemon daemon is already running (pid {pid}) at {target}.")
                } else {
                    format!(
                        "AdeckDaemon daemon started (pid {pid}) at {target}.\nLogs: {}",
                        v["log_file"].as_str().unwrap_or("-")
                    )
                }
            })
        }
        Commands::Stop => {
            let out = stop_daemon_inner(&endpoint).await?;
            emit_output(&out, as_json, |v| {
                if v["stopped"].as_bool() == Some(true) {
                    format!(
                        "AdeckDaemon daemon (pid {}) stopped.",
                        v["pid"].as_u64().unwrap_or(0)
                    )
                } else if let Some(pid) = v["cleaned_stale_pid"].as_u64() {
                    format!("Removed stale PID file ({pid}); daemon was not running.")
                } else {
                    "AdeckDaemon daemon is not running.".to_string()
                }
            })
        }
        Commands::Restart {
            http_bind,
            permission_policy,
        } => {
            let stopped = stop_daemon_inner(&endpoint).await.ok();
            let started = start_daemon_inner(&endpoint, http_bind, permission_policy).await?;
            let out = serde_json::json!({
                "ok": true,
                "restarted": true,
                "stopped_pid": stopped.as_ref().and_then(|v| v.get("pid")).cloned().unwrap_or(serde_json::Value::Null),
                "pid": started["pid"],
                "endpoint": started["endpoint"],
                "log_file": started["log_file"],
                "next_commands": ["adeck-daemon status", "adeck-daemon logs"]
            });
            emit_output(&out, as_json, |v| {
                format!(
                    "AdeckDaemon daemon restarted (pid {}) at {}.",
                    v["pid"].as_u64().unwrap_or(0),
                    v["endpoint"].as_str().unwrap_or(&endpoint)
                )
            })
        }
        Commands::Logs { lines, follow, err } => run_logs(lines, follow, err, as_json).await,
        Commands::Ask {
            prompt,
            session,
            agent,
            cli: coordinator_cli,
            model,
            workspace,
        } => {
            run_quick_ask(
                &endpoint,
                prompt,
                session,
                agent,
                coordinator_cli,
                model,
                workspace,
            )
            .await
        }
        Commands::Events { since, limit } => run_events(&endpoint, since, limit, as_json).await,
        Commands::Serve {
            http_bind,
            permission_policy,
        } => run_serve(http_bind, permission_policy, cloud_factory).await,
        Commands::Doctor => run_doctor(&endpoint).await,
        Commands::Config { action } => match action {
            ConfigAction::Show => {
                let resp = get_json(&endpoint, "/v1/config").await?;
                println!("{}", serde_json::to_string_pretty(&resp)?);
                Ok(())
            }
        },
        Commands::Sync { action } => run_sync_cmd(&endpoint, action).await,
        Commands::Hub { action } => run_hub_cmd(&endpoint, action).await,
        Commands::ConfigAsset { action } => run_config_asset_cmd(&endpoint, action).await,
        Commands::Daemon { remove } => {
            let cfg = EngineConfig::from_env();
            let platform = if cfg!(target_os = "macos") {
                "macos"
            } else {
                "linux"
            };
            let out = if remove {
                match service::remove_daemon()? {
                    Some(p) => serde_json::json!({
                        "ok": true,
                        "action": "remove",
                        "changed": true,
                        "platform": platform,
                        "service_file": p,
                        "next_commands": ["adeck-daemon status"]
                    }),
                    None => serde_json::json!({
                        "ok": true,
                        "action": "remove",
                        "changed": false,
                        "platform": platform,
                        "service_file": serde_json::Value::Null,
                        "message": "No background service definition found."
                    }),
                }
            } else {
                let p = service::install_daemon(&cfg)?;
                serde_json::json!({
                    "ok": true,
                    "action": "install",
                    "changed": true,
                    "platform": platform,
                    "service_file": p,
                    "next_commands": ["adeck-daemon status", "adeck-daemon logs"]
                })
            };
            emit_output(&out, as_json, |v| {
                let action = v["action"].as_str().unwrap_or("install");
                match v["service_file"].as_str() {
                    Some(path) if action == "remove" => {
                        format!("Removed background service definition: {path}")
                    }
                    Some(path) => format!("Installed background service definition: {path}"),
                    None => "No background service definition found.".to_string(),
                }
            })
        }
        Commands::Target { action } => run_target_cmd(&endpoint, action).await,
        Commands::Session { action } => run_session_cmd(&endpoint, action).await,
        Commands::Dispatch { action } => run_dispatch_cmd(&endpoint, action).await,
        Commands::Attention { action } => run_attention_cmd(&endpoint, action).await,
        Commands::Channel { action } => run_channel_cmd(&endpoint, action, as_json).await,
        Commands::Agent { action } => run_agent_cmd(&endpoint, action).await,
        Commands::Memory { action } => run_memory_cmd(&endpoint, action).await,
        Commands::Bot { action } => run_bot_cmd(&endpoint, action).await,
        Commands::Cron { action } => run_cron_cmd(&endpoint, action).await,
        Commands::Remote { action } => run_remote_cmd(&endpoint, action, as_json).await,
        Commands::Bridge { tool, payload } => {
            let body: serde_json::Value =
                serde_json::from_str(&payload).context("--payload must be a valid JSON object")?;
            let resp = post_json(&endpoint, &format!("/v1/bridge/{tool}"), &body).await?;
            println!("{}", serde_json::to_string_pretty(&resp)?);
            Ok(())
        }
        Commands::HookBridge { .. } => {
            // Fast-pathed in `main()` before Tokio initializes; unreachable here.
            Ok(())
        }
    }
}

fn emit_output<F>(value: &serde_json::Value, as_json: bool, render_text: F) -> Result<()>
where
    F: FnOnce(&serde_json::Value) -> String,
{
    if as_json {
        println!("{}", serde_json::to_string_pretty(value)?);
    } else {
        println!("{}", render_text(value));
    }
    Ok(())
}

fn emit_cli_error(err: &anyhow::Error, format: OutputFormat) {
    let message = format!("{err:#}");
    let (error_code, hint, next_commands) = classify_cli_error(&message);
    if format == OutputFormat::Json {
        let payload = serde_json::json!({
            "ok": false,
            "error": message,
            "error_code": error_code,
            "hint": hint,
            "next_commands": next_commands,
        });
        if let Ok(text) = serde_json::to_string_pretty(&payload) {
            println!("{text}");
            return;
        }
    }
    eprintln!("Error: {message}");
    if !hint.is_empty() {
        eprintln!("Hint: {hint}");
    }
}

fn classify_cli_error(message: &str) -> (&'static str, &'static str, Vec<&'static str>) {
    let lower = message.to_ascii_lowercase();
    if lower.contains("cannot reach adeck-daemon daemon") || lower.contains("connection refused") {
        (
            "daemon_unreachable",
            "Start the headless AdeckDaemon daemon in the background, then retry.",
            vec!["adeck-daemon start", "adeck-daemon status", "adeck-daemon doctor"],
        )
    } else if lower.contains("not found") {
        (
            "not_found",
            "List existing resources first to inspect valid IDs or names.",
            vec!["adeck-daemon status", "adeck-daemon schema"],
        )
    } else if lower.contains("valid json") {
        (
            "invalid_json",
            "Pass a valid JSON object string (for example: '{\"key\":\"value\"}').",
            vec!["adeck-daemon schema"],
        )
    } else if lower.contains("expired") || lower.contains("timed out") {
        (
            "timeout",
            "Retry the operation or check daemon logs for details.",
            vec!["adeck-daemon logs --err", "adeck-daemon status"],
        )
    } else {
        (
            "command_failed",
            "Run `adeck-daemon status` or `adeck-daemon schema` to verify daemon state and arguments.",
            vec!["adeck-daemon status", "adeck-daemon schema"],
        )
    }
}

async fn run_serve(
    http_bind_override: Option<String>,
    permission_policy_override: Option<String>,
    cloud_factory: CloudExtensionFactory,
) -> Result<()> {
    let mut cfg = EngineConfig::from_env();
    if let Some(bind) = http_bind_override {
        let trimmed = bind.trim().to_string();
        cfg.http_bind = if trimmed.is_empty() { None } else { Some(trimmed) };
    }
    if let Some(pol) = permission_policy_override {
        cfg.permission_policy = PermissionPolicy::from_str_lossy(&pol);
    }

    cfg.ensure_layout()?;
    let _instance_lock = crate::instance_lock::DaemonInstanceLock::try_acquire(&cfg.lock_file_path())?;

    let ctx = AppContext::initialize_with_cloud(cfg.clone(), cloud_factory)?;
    let pid_path = cfg.data_dir.join("adeck-daemon.pid");
    let _ = std::fs::write(&pid_path, std::process::id().to_string());

    ctx.ingress.start()?;
    ctx.broker.reconcile_on_startup().await;
    ctx.broker.start_background_loops(
        ctx.adeck_daemon_bin.clone(),
        ctx.bridge_control_socket.clone(),
        ctx.bridge_base_url.clone(),
    );

    // Auto-connect SSH targets marked auto_connect=true.
    if let Ok(targets) = ctx.store.list_targets() {
        for t in targets {
            if t.kind == adeck_daemon_core::TargetKind::Ssh && t.auto_connect {
                let ssh = std::sync::Arc::clone(&ctx.ssh);
                tokio::spawn(async move {
                    let _ = ssh.connect_tunnel(&t).await;
                });
            }
        }
    }

    // Start independent bot channels (WeChat Claw, Feishu CLI) + proactive outbound push + cloud sync + remote host.
    ctx.channels.start_outbound_notifier();
    ctx.broker.reconcile_interrupted_coordinator_turns().await;
    ctx.channels.start_all_enabled();
    ctx.cloud.start_background();
    ctx.remote_host.start_background();

    let uds_router = api::build_uds_router(ctx.clone());

    // Always bind the local Unix Domain Socket (`~/.adeck/daemon/control.sock`).
    if let Some(parent) = cfg.control_socket_path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    if cfg.control_socket_path.exists() {
        let _ = std::fs::remove_file(&cfg.control_socket_path);
    }
    let uds_listener = UnixListener::bind(&cfg.control_socket_path).with_context(|| {
        format!(
            "failed to bind control socket at {}",
            cfg.control_socket_path.display()
        )
    })?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(
            &cfg.control_socket_path,
            std::fs::Permissions::from_mode(0o600),
        );
    }

    let endpoint_path = cfg.http_endpoint_file_path();
    let tcp_task = if let Some(bind_addr) = cfg.effective_tcp_bind() {
        let tcp_listener = TcpListener::bind(&bind_addr)
            .await
            .with_context(|| format!("failed to bind HTTP server at {bind_addr}"))?;
        let local_addr = tcp_listener
            .local_addr()
            .context("failed to read bound loopback TCP address")?;
        let bound_str = local_addr.to_string();
        ctx.set_tcp_bound_addr(bound_str.clone());

        let auth_token = format!(
            "{}{}",
            uuid::Uuid::new_v4().simple(),
            uuid::Uuid::new_v4().simple()
        );
        let endpoint_payload = serde_json::json!({
            "url": format!("http://{bound_str}"),
            "host": local_addr.ip().to_string(),
            "port": local_addr.port(),
            "token": auth_token,
            "pid": std::process::id(),
            "data_dir": cfg.data_dir,
        });
        write_private_json_atomic(&endpoint_path, &endpoint_payload)?;

        let allow_unauth = std::env::var("ADECK_DAEMON_ALLOW_UNAUTHENTICATED_TCP")
            .ok()
            .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
        let router_tcp = if allow_unauth {
            api::build_router(ctx.clone())
        } else {
            api::build_authenticated_tcp_router(ctx.clone(), auth_token)
        };
        Some(tokio::spawn(async move {
            let _ = axum::serve(tcp_listener, router_tcp).await;
        }))
    } else {
        None
    };

    info!(
        http = ?ctx.effective_http_bind(),
        control_sock = %cfg.control_socket_path.display(),
        hook_sock = %cfg.hook_socket_path.display(),
        http_endpoint = %endpoint_path.display(),
        permission_policy = %ctx.ingress.permission_policy().as_str(),
        "AdeckDaemon engine started"
    );

    let uds_task = tokio::spawn(async move {
        let _ = axum::serve(uds_listener, uds_router).await;
    });

    wait_for_shutdown_signal().await;
    info!("shutting down AdeckDaemon engine");
    uds_task.abort();
    if let Some(task) = tcp_task {
        task.abort();
    }
    ctx.shutdown();
    let _ = std::fs::remove_file(&cfg.control_socket_path);
    let _ = std::fs::remove_file(&endpoint_path);
    let _ = std::fs::remove_file(&pid_path);
    Ok(())
}

fn write_private_json_atomic(path: &std::path::Path, value: &serde_json::Value) -> Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let tmp_path = path.with_extension(format!("tmp.{}", std::process::id()));
    let payload = serde_json::to_vec_pretty(value)?;
    std::fs::write(&tmp_path, payload)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&tmp_path, std::fs::Permissions::from_mode(0o600));
    }
    std::fs::rename(&tmp_path, path)?;
    Ok(())
}

async fn wait_for_shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut term = signal(SignalKind::terminate()).ok();
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = async {
                if let Some(ref mut sig) = term {
                    sig.recv().await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

async fn run_doctor(api_url: &str) -> Result<()> {
    let cfg = EngineConfig::from_env();
    let reg = adeck_daemon_core::CliAdapterRegistry::load_embedded()?;
    let installed = reg.discover_local_installed();
    let health = get_json_with_timeout(api_url, "/v1/health", Duration::from_millis(800))
        .await
        .ok();
    let daemon_running = health.as_ref().and_then(|v| v["ok"].as_bool()).unwrap_or(false);
    let next_commands: Vec<&str> = if daemon_running {
        vec!["adeck-daemon status", "adeck-daemon schema", "adeck-daemon channel list"]
    } else {
        vec!["adeck-daemon start", "adeck-daemon status", "adeck-daemon schema"]
    };
    let out = serde_json::json!({
        "ok": true,
        "version": env!("CARGO_PKG_VERSION"),
        "daemon_running": daemon_running,
        "daemon_pid": health.as_ref().and_then(|v| v.get("pid")).cloned().unwrap_or(serde_json::Value::Null),
        "api_url": api_url,
        "data_dir": cfg.data_dir,
        "db_path": cfg.db_path(),
        "control_socket": cfg.control_socket_path,
        "control_socket_exists": cfg.control_socket_path.exists(),
        "hook_socket": cfg.hook_socket_path,
        "http_bind": cfg.http_bind,
        "default_coordinator_cli": cfg.default_coordinator_cli,
        "installed_local_clis": installed,
        "next_commands": next_commands,
    });
    println!("{}", serde_json::to_string_pretty(&out)?);
    Ok(())
}

async fn run_target_cmd(api_url: &str, action: TargetAction) -> Result<()> {
    let resp = match action {
        TargetAction::List => get_json(api_url, "/v1/targets").await?,
        TargetAction::Add {
            name,
            host,
            user,
            port,
            identity_file,
            auth_socket,
            inject_mode,
            auto_connect,
        } => {
            let mode = match inject_mode.as_str() {
                "scoped" => InjectMode::Scoped,
                "host_wide" | "global" => InjectMode::HostWide,
                _ => InjectMode::Both,
            };
            post_json(
                api_url,
                "/v1/targets",
                &serde_json::json!({
                    "name": name,
                    "host": host,
                    "user": user,
                    "port": port,
                    "identity_file": identity_file,
                    "auth_socket": auth_socket,
                    "inject_mode": mode,
                    "auto_connect": auto_connect,
                }),
            )
            .await?
        }
        TargetAction::Probe { target } => {
            post_json(api_url, &format!("/v1/targets/{target}/probe"), &serde_json::json!({})).await?
        }
        TargetAction::Inject { target, global } => {
            post_json(
                api_url,
                &format!("/v1/targets/{target}/inject"),
                &serde_json::json!({ "global": global }),
            )
            .await?
        }
        TargetAction::Uninject { target } => {
            post_json(api_url, &format!("/v1/targets/{target}/uninject"), &serde_json::json!({})).await?
        }
        TargetAction::Connect { target } => {
            post_json(api_url, &format!("/v1/targets/{target}/connect"), &serde_json::json!({})).await?
        }
        TargetAction::Disconnect { target } => {
            post_json(api_url, &format!("/v1/targets/{target}/disconnect"), &serde_json::json!({})).await?
        }
        TargetAction::TestTunnel { target } => {
            post_json(api_url, &format!("/v1/targets/{target}/test-tunnel"), &serde_json::json!({})).await?
        }
        TargetAction::Passive { target } => {
            let path = match target {
                Some(t) => format!("/v1/passive-sessions?target_id={t}"),
                None => "/v1/passive-sessions".to_string(),
            };
            get_json(api_url, &path).await?
        }
        TargetAction::Delete { target } => delete_json(api_url, &format!("/v1/targets/{target}")).await?,
    };
    println!("{}", serde_json::to_string_pretty(&resp)?);
    Ok(())
}

async fn run_session_cmd(api_url: &str, action: SessionAction) -> Result<()> {
    let resp = match action {
        SessionAction::List => get_json(api_url, "/v1/sessions").await?,
        SessionAction::New {
            title,
            agent,
            workspace,
            executor,
        } => {
            post_json(
                api_url,
                "/v1/sessions",
                &serde_json::json!({
                    "title": title,
                    "agent_id": agent,
                    "default_workspace": workspace,
                    "default_executor": executor,
                    "channel_kind": "cli",
                }),
            )
            .await?
        }
        SessionAction::Messages { session_id } => {
            get_json(api_url, &format!("/v1/sessions/{session_id}/messages")).await?
        }
        SessionAction::Search { query, limit } => {
            let encoded = percent_encode(&query);
            get_json(api_url, &format!("/v1/sessions/search?q={encoded}&limit={limit}")).await?
        }
        SessionAction::Ask {
            session_id,
            prompt,
            agent,
            cli,
            model,
        } => {
            post_json(
                api_url,
                &format!("/v1/sessions/{session_id}/turns"),
                &serde_json::json!({
                    "prompt": prompt,
                    "agent_id": agent,
                    "coordinator_cli": cli,
                    "model": model,
                }),
            )
            .await?
        }
    };
    println!("{}", serde_json::to_string_pretty(&resp)?);
    Ok(())
}

async fn run_dispatch_cmd(api_url: &str, action: DispatchAction) -> Result<()> {
    let resp = match action {
        DispatchAction::List { active_only } => {
            get_json(api_url, &format!("/v1/dispatches?active_only={active_only}")).await?
        }
        DispatchAction::Start {
            session_id,
            target,
            executor,
            model,
            surface,
            workspace,
            worktree,
            prompt,
        } => {
            let surface_enum = if surface == "tmux" {
                ExecutionSurface::Tmux
            } else {
                ExecutionSurface::Headless
            };
            let wt_enum = match worktree.as_str() {
                "always" | "true" => WorktreePolicy::Always,
                "never" | "false" => WorktreePolicy::Never,
                _ => WorktreePolicy::Auto,
            };
            post_json(
                api_url,
                "/v1/dispatches",
                &serde_json::json!({
                    "session_id": session_id,
                    "target_id": target,
                    "executor": executor,
                    "model": model,
                    "surface": surface_enum,
                    "workspace_path": workspace,
                    "worktree_policy": wt_enum,
                    "prompt": prompt,
                }),
            )
            .await?
        }
        DispatchAction::Inspect { dispatch_id } => {
            get_json(api_url, &format!("/v1/dispatches/{dispatch_id}")).await?
        }
        DispatchAction::Steer {
            dispatch_id,
            message,
        } => {
            post_json(
                api_url,
                &format!("/v1/dispatches/{dispatch_id}/steer"),
                &serde_json::json!({ "message": message }),
            )
            .await?
        }
        DispatchAction::Followup {
            dispatch_id,
            prompt,
        } => {
            post_json(
                api_url,
                &format!("/v1/dispatches/{dispatch_id}/followup"),
                &serde_json::json!({ "prompt": prompt }),
            )
            .await?
        }
        DispatchAction::Stop { dispatch_id } => {
            post_json(
                api_url,
                &format!("/v1/dispatches/{dispatch_id}/stop"),
                &serde_json::json!({}),
            )
            .await?
        }
        DispatchAction::Attach { dispatch_id } => {
            get_json(api_url, &format!("/v1/dispatches/{dispatch_id}/attach")).await?
        }
    };
    println!("{}", serde_json::to_string_pretty(&resp)?);
    Ok(())
}

async fn run_attention_cmd(api_url: &str, action: AttentionAction) -> Result<()> {
    let resp = match action {
        AttentionAction::List { all } => {
            get_json(api_url, &format!("/v1/attentions?open_only={}", !all)).await?
        }
        AttentionAction::Resolve {
            attention_id,
            decision,
            answer,
        } => {
            let state = if decision == "deny" {
                "dismissed"
            } else {
                "resolved"
            };
            post_json(
                api_url,
                &format!("/v1/attentions/{attention_id}/resolve"),
                &serde_json::json!({
                    "state": state,
                    "decision": decision,
                    "answer": answer,
                }),
            )
            .await?
        }
    };
    println!("{}", serde_json::to_string_pretty(&resp)?);
    Ok(())
}

async fn run_channel_cmd(api_url: &str, action: ChannelAction, as_json: bool) -> Result<()> {
    match action {
        ChannelAction::List => {
            let resp = get_json(api_url, "/v1/channels").await?;
            println!("{}", serde_json::to_string_pretty(&resp)?);
        }
        ChannelAction::AddFeishu {
            name,
            profile,
            cli_path,
            brand,
            bot_open_id,
            default_chat_id,
            agent,
            default_executor,
        } => {
            let cfg = FeishuCliConfig {
                cli_path,
                profile,
                brand,
                app_id: None,
                bot_name: None,
                group_enabled: true,
                group_mention_only: true,
                bot_open_id,
                default_chat_id,
            };
            let resp = post_json(
                api_url,
                "/v1/channels",
                &serde_json::json!({
                    "name": name,
                    "kind": "feishu_cli",
                    "enabled": true,
                    "config": cfg,
                    "agent_id": agent,
                    "default_executor": default_executor,
                }),
            )
            .await?;
            println!("{}", serde_json::to_string_pretty(&resp)?);
        }
        ChannelAction::LoginWechat {
            name,
            base_url,
            agent,
            default_executor,
            no_wait,
        } => {
            let created = post_json(
                api_url,
                "/v1/channels",
                &serde_json::json!({
                    "name": name,
                    "kind": "wechat_claw",
                    "enabled": true,
                    "config": {},
                    "agent_id": agent,
                    "default_executor": default_executor,
                }),
            )
            .await?;
            let ch_id = created["channel"]["id"]
                .as_str()
                .context("failed to create WeChat Claw channel")?
                .to_string();

            let qr = wechat_claw::request_qr_code(base_url.as_deref()).await?;
            let poll_cmd = format!(
                "adeck-daemon channel poll-wechat --channel {ch_id} --base-url {} --qrcode {}",
                qr.base_url, qr.qrcode
            );

            if no_wait {
                let out = serde_json::json!({
                    "ok": true,
                    "event": "qr_ready",
                    "status": "awaiting_scan",
                    "channel_id": ch_id,
                    "channel_name": name,
                    "qr_url": qr.qrcode_img_content,
                    "qrcode": qr.qrcode,
                    "base_url": qr.base_url,
                    "hint": "Present qr_url to the user to scan with WeChat, then poll using next_commands.",
                    "next_commands": [poll_cmd]
                });
                emit_output(&out, as_json, |v| {
                    format!(
                        "Scan this WeChat Claw QR URL to bind channel `{name}`:\n  {}\nThen run: {}",
                        v["qr_url"].as_str().unwrap_or(""),
                        poll_cmd
                    )
                })?;
                return Ok(());
            }

            if as_json {
                println!(
                    "{}",
                    serde_json::to_string(&serde_json::json!({
                        "ok": true,
                        "event": "qr_ready",
                        "status": "awaiting_scan",
                        "channel_id": ch_id,
                        "channel_name": name,
                        "qr_url": qr.qrcode_img_content,
                        "qrcode": qr.qrcode,
                        "base_url": qr.base_url,
                    }))?
                );
            } else {
                println!("Scan this WeChat Claw QR URL to bind channel `{name}`:");
                println!("  {}", qr.qrcode_img_content);
                println!("Waiting for confirmation...");
            }

            let mut printed_scanned = false;
            for _ in 0..40 {
                let poll = post_json(
                    api_url,
                    &format!("/v1/channels/{ch_id}/wechat/poll-qr"),
                    &serde_json::json!({
                        "base_url": qr.base_url,
                        "qrcode": qr.qrcode,
                    }),
                )
                .await?;
                let status = poll["poll"]["status"].as_str().unwrap_or("wait");
                if status == "confirmed" {
                    if as_json {
                        println!(
                            "{}",
                            serde_json::to_string(&serde_json::json!({
                                "ok": true,
                                "event": "confirmed",
                                "status": "connected",
                                "channel_id": ch_id,
                                "channel_name": name,
                                "poll": poll["poll"],
                            }))?
                        );
                    } else {
                        println!("WeChat Claw channel `{name}` bound and connected!");
                    }
                    return Ok(());
                }
                if (status == "scanned" || status == "scaned") && !printed_scanned {
                    printed_scanned = true;
                    if as_json {
                        println!(
                            "{}",
                            serde_json::to_string(&serde_json::json!({
                                "ok": true,
                                "event": "scanned",
                                "status": "scanned",
                                "channel_id": ch_id,
                                "channel_name": name,
                            }))?
                        );
                    } else {
                        println!("QR code scanned — please confirm on your phone...");
                    }
                }
                if status == "expired" {
                    bail!("QR code expired; please re-run `adeck-daemon channel login-wechat`");
                }
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
            bail!("timed out waiting for WeChat Claw QR scan");
        }
        ChannelAction::PollWechat {
            channel,
            base_url,
            qrcode,
        } => {
            let resp = post_json(
                api_url,
                &format!("/v1/channels/{channel}/wechat/poll-qr"),
                &serde_json::json!({
                    "base_url": base_url,
                    "qrcode": qrcode,
                }),
            )
            .await?;
            println!("{}", serde_json::to_string_pretty(&resp)?);
        }
        ChannelAction::AddWebhook { name, url, agent } => {
            let resp = post_json(
                api_url,
                "/v1/channels",
                &serde_json::json!({
                    "name": name,
                    "kind": "webhook",
                    "enabled": true,
                    "agent_id": agent,
                    "config": { "url": url },
                }),
            )
            .await?;
            println!("{}", serde_json::to_string_pretty(&resp)?);
        }
        ChannelAction::Enable { channel } => {
            let resp = patch_json(
                api_url,
                &format!("/v1/channels/{channel}"),
                &serde_json::json!({ "enabled": true }),
            )
            .await?;
            println!("{}", serde_json::to_string_pretty(&resp)?);
        }
        ChannelAction::Disable { channel } => {
            let resp = patch_json(
                api_url,
                &format!("/v1/channels/{channel}"),
                &serde_json::json!({ "enabled": false }),
            )
            .await?;
            println!("{}", serde_json::to_string_pretty(&resp)?);
        }
        ChannelAction::Delete { channel } => {
            let resp = delete_json(api_url, &format!("/v1/channels/{channel}")).await?;
            println!("{}", serde_json::to_string_pretty(&resp)?);
        }
    }
    Ok(())
}

async fn run_sync_cmd(api_url: &str, action: SyncAction) -> Result<()> {
    match action {
        SyncAction::Export {
            output,
            include_secrets,
        } => {
            let resp = get_json(
                api_url,
                &format!("/v1/sync/snapshot?include_secrets={include_secrets}"),
            )
            .await?;
            let snap = resp.get("snapshot").unwrap_or(&resp);
            let pretty = serde_json::to_string_pretty(snap)?;
            if let Some(path) = output {
                std::fs::write(&path, &pretty)
                    .with_context(|| format!("failed to write snapshot to {path}"))?;
                println!(
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "ok": true,
                        "written_to": path,
                    }))?
                );
            } else {
                println!("{pretty}");
            }
        }
        SyncAction::Import { path } => {
            let raw = std::fs::read_to_string(&path)
                .with_context(|| format!("failed to read snapshot from {path}"))?;
            let val: serde_json::Value =
                serde_json::from_str(&raw).context("snapshot file is not valid JSON")?;
            let payload = val.get("snapshot").unwrap_or(&val);
            let resp = post_json(api_url, "/v1/sync/import", payload).await?;
            println!("{}", serde_json::to_string_pretty(&resp)?);
        }
    }
    Ok(())
}

async fn run_hub_cmd(api_url: &str, action: HubAction) -> Result<()> {
    let path = match action {
        HubAction::Overview => "/v1/hub/overview",
        HubAction::Health => "/v1/hub/agents/health",
        HubAction::Discover => "/v1/hub/discover",
        HubAction::Snapshots => "/v1/hub/snapshots",
        HubAction::Whitelist => "/v1/hub/whitelist",
    };
    let resp = get_json(api_url, path).await?;
    println!("{}", serde_json::to_string_pretty(&resp)?);
    Ok(())
}

async fn run_config_asset_cmd(api_url: &str, action: ConfigAssetAction) -> Result<()> {
    let resp = match action {
        ConfigAssetAction::List { kind } => {
            let path = match kind {
                Some(k) => format!("/v1/vault/configs?kind={k}"),
                None => "/v1/vault/configs".to_string(),
            };
            get_json(api_url, &path).await?
        }
        ConfigAssetAction::Add {
            kind,
            slug,
            title,
            description,
            payload_json,
        } => {
            let payload: serde_json::Value =
                serde_json::from_str(&payload_json).context("--payload-json must be valid JSON")?;
            post_json(
                api_url,
                "/v1/vault/configs",
                &serde_json::json!({
                    "kind": kind,
                    "slug": slug,
                    "title": title.unwrap_or_default(),
                    "description": description,
                    "payload": payload,
                }),
            )
            .await?
        }
        ConfigAssetAction::Delete { id } => {
            delete_json(api_url, &format!("/v1/vault/configs/{id}")).await?
        }
    };
    println!("{}", serde_json::to_string_pretty(&resp)?);
    Ok(())
}

fn resolve_cli_system_prompt(
    inline: Option<String>,
    file: Option<PathBuf>,
) -> Result<Option<String>> {
    match (inline, file) {
        (Some(_), Some(_)) => {
            anyhow::bail!("specify either --system-prompt or --system-prompt-file, not both")
        }
        (Some(text), None) => Ok(Some(text)),
        (None, Some(path)) => {
            let content = std::fs::read_to_string(&path)
                .with_context(|| format!("failed to read --system-prompt-file {}", path.display()))?;
            Ok(Some(content))
        }
        (None, None) => Ok(None),
    }
}

#[allow(clippy::too_many_arguments)]
fn merge_agent_update_payload(
    existing: &serde_json::Value,
    title: Option<String>,
    description: Option<String>,
    system_prompt: Option<String>,
    soul: Option<String>,
    target: Option<String>,
    executor: Option<String>,
    model: Option<String>,
    effort: Option<String>,
    permission_mode: Option<String>,
    workspace: Option<String>,
    enabled: Option<bool>,
    clear_executor: bool,
    clear_model: bool,
    clear_effort: bool,
    clear_permission_mode: bool,
    clear_workspace: bool,
) -> Result<serde_json::Value> {
    let existing_name = existing["name"]
        .as_str()
        .or_else(|| existing["id"].as_str())
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| anyhow::anyhow!("existing bot payload is missing name/id"))?;

    let opt_str = |key: &str| -> Option<String> {
        existing[key]
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
    };

    let merged_executor = if clear_executor {
        None
    } else {
        executor.or_else(|| opt_str("default_executor"))
    };
    let merged_model = if clear_model {
        None
    } else {
        model.or_else(|| opt_str("default_model"))
    };
    let merged_effort = if clear_effort {
        None
    } else {
        effort.or_else(|| opt_str("default_reasoning_effort"))
    };
    let merged_mode = if clear_permission_mode {
        None
    } else {
        permission_mode.or_else(|| opt_str("default_permission_mode"))
    };
    let merged_workspace = if clear_workspace {
        None
    } else {
        workspace.or_else(|| opt_str("default_workspace"))
    };

    let mut payload = serde_json::json!({
        "name": existing_name,
        "title": title.unwrap_or_else(|| existing["title"].as_str().unwrap_or(existing_name).to_string()),
        "description": description.unwrap_or_else(|| existing["description"].as_str().unwrap_or("").to_string()),
        "system_prompt": system_prompt.unwrap_or_else(|| existing["system_prompt"].as_str().unwrap_or("").to_string()),
        "soul": soul.unwrap_or_else(|| existing["soul"].as_str().unwrap_or("").to_string()),
        "default_target_id": target.or_else(|| opt_str("default_target_id")),
        "default_executor": merged_executor,
        "default_model": merged_model,
        "default_reasoning_effort": merged_effort,
        "default_permission_mode": merged_mode,
        "default_workspace": merged_workspace,
        "enabled": enabled.unwrap_or_else(|| existing["enabled"].as_bool().unwrap_or(true)),
    });
    if let Some(rules) = existing.get("delegation_rules").filter(|v| v.is_array()) {
        payload["delegation_rules"] = rules.clone();
    }
    Ok(payload)
}

fn parse_cli_delegation_rules(raw: Option<String>) -> Result<Option<serde_json::Value>> {
    let Some(text) = raw else {
        return Ok(None);
    };
    let parsed: serde_json::Value = serde_json::from_str(&text)
        .context("failed to parse --delegation-rules as a JSON array")?;
    if !parsed.is_array() {
        anyhow::bail!("--delegation-rules must be a JSON array");
    }
    Ok(Some(parsed))
}

async fn run_agent_cmd(api_url: &str, action: AgentAction) -> Result<()> {
    let resp = match action {
        AgentAction::List => get_json(api_url, "/v1/agents").await?,
        AgentAction::Show { agent } => get_json(api_url, &format!("/v1/agents/{agent}")).await?,
        AgentAction::Add {
            name,
            title,
            description,
            system_prompt,
            system_prompt_file,
            soul,
            target,
            executor,
            model,
            effort,
            permission_mode,
            workspace,
            delegation_rules,
            disabled,
        } => {
            let prompt = resolve_cli_system_prompt(system_prompt, system_prompt_file)?
                .unwrap_or_default();
            let parsed_rules = parse_cli_delegation_rules(delegation_rules)?;
            let mut body = serde_json::json!({
                "name": name,
                "title": title.unwrap_or_default(),
                "description": description,
                "system_prompt": prompt,
                "soul": soul,
                "default_target_id": target.or_else(|| Some("local".to_string())),
                "default_executor": executor,
                "default_model": model,
                "default_reasoning_effort": effort,
                "default_permission_mode": permission_mode,
                "default_workspace": workspace,
                "enabled": !disabled,
            });
            if let Some(rules) = parsed_rules {
                body["delegation_rules"] = rules;
            }
            post_json(api_url, "/v1/agents", &body).await?
        }
        AgentAction::Update {
            agent,
            title,
            description,
            system_prompt,
            system_prompt_file,
            soul,
            target,
            executor,
            model,
            effort,
            permission_mode,
            workspace,
            delegation_rules,
            enable,
            disable,
            clear_executor,
            clear_model,
            clear_effort,
            clear_permission_mode,
            clear_workspace,
            clear_delegation_rules,
        } => {
            if enable && disable {
                anyhow::bail!("specify either --enable or --disable, not both");
            }
            let prompt = resolve_cli_system_prompt(system_prompt, system_prompt_file)?;
            let parsed_rules = parse_cli_delegation_rules(delegation_rules)?;
            let enabled = if enable {
                Some(true)
            } else if disable {
                Some(false)
            } else {
                None
            };
            let current = get_json(api_url, &format!("/v1/agents/{agent}")).await?;
            let existing = current
                .get("agent")
                .filter(|v| v.is_object())
                .ok_or_else(|| anyhow::anyhow!("bot '{agent}' not found"))?;
            let mut payload = merge_agent_update_payload(
                existing,
                title,
                description,
                prompt,
                soul,
                target,
                executor,
                model,
                effort,
                permission_mode,
                workspace,
                enabled,
                clear_executor,
                clear_model,
                clear_effort,
                clear_permission_mode,
                clear_workspace,
            )?;
            if clear_delegation_rules {
                payload["delegation_rules"] = serde_json::json!([]);
            } else if let Some(rules) = parsed_rules {
                payload["delegation_rules"] = rules;
            }
            post_json(api_url, "/v1/agents", &payload).await?
        }
        AgentAction::Delete { agent } => {
            delete_json(api_url, &format!("/v1/agents/{agent}")).await?
        }
        AgentAction::DefaultConfig => get_json(api_url, "/v1/agents/default-config").await?,
        AgentAction::RecommendModels { apply, force } => {
            if apply {
                post_json(
                    api_url,
                    "/v1/agents/auto-assign-models",
                    &serde_json::json!({ "force": force }),
                )
                .await?
            } else {
                get_json(api_url, "/v1/agents/recommended-models").await?
            }
        }
    };
    println!("{}", serde_json::to_string_pretty(&resp)?);
    Ok(())
}

async fn run_memory_cmd(api_url: &str, action: MemoryAction) -> Result<()> {
    let resp = match action {
        MemoryAction::List { agent, limit } => {
            let path = match agent {
                Some(a) => format!("/v1/memories?agent_id={a}&limit={limit}"),
                None => format!("/v1/memories?limit={limit}"),
            };
            get_json(api_url, &path).await?
        }
        MemoryAction::Add {
            summary,
            content,
            scope,
            agent,
            layer,
        } => {
            post_json(
                api_url,
                "/v1/memories",
                &serde_json::json!({
                    "scope": scope,
                    "agent_id": agent,
                    "layer": layer,
                    "summary": summary,
                    "content": content.unwrap_or_default(),
                }),
            )
            .await?
        }
        MemoryAction::Search {
            query,
            agent,
            limit,
        } => {
            let encoded = percent_encode(&query);
            let path = match agent {
                Some(a) => format!("/v1/memories/search?q={encoded}&agent_id={a}&limit={limit}"),
                None => format!("/v1/memories/search?q={encoded}&limit={limit}"),
            };
            get_json(api_url, &path).await?
        }
        MemoryAction::Approve { id } => {
            post_json(api_url, &format!("/v1/memories/{id}/approve"), &serde_json::json!({})).await?
        }
        MemoryAction::Pin { id, pinned } => {
            post_json(
                api_url,
                &format!("/v1/memories/{id}/pin"),
                &serde_json::json!({ "pinned": pinned }),
            )
            .await?
        }
        MemoryAction::Delete { id } => delete_json(api_url, &format!("/v1/memories/{id}")).await?,
    };
    println!("{}", serde_json::to_string_pretty(&resp)?);
    Ok(())
}

async fn run_bot_cmd(api_url: &str, action: BotAction) -> Result<()> {
    let resp = match action {
        BotAction::List => get_json(api_url, "/v1/channels").await?,
        BotAction::Send {
            channel,
            target,
            target_type,
            text,
        } => {
            post_json(
                api_url,
                "/v1/bot/send",
                &serde_json::json!({
                    "channel_id": channel,
                    "target_id": target,
                    "target_type": target_type,
                    "text": text,
                }),
            )
            .await?
        }
    };
    println!("{}", serde_json::to_string_pretty(&resp)?);
    Ok(())
}

async fn run_cron_cmd(api_url: &str, action: CronAction) -> Result<()> {
    let resp = match action {
        CronAction::List { agent } => {
            let path = match agent.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                Some(agent_id) => format!("/v1/cron?agent_id={}", percent_encode(agent_id)),
                None => "/v1/cron".to_string(),
            };
            get_json(api_url, &path).await?
        }
        CronAction::Add {
            name,
            schedule_kind,
            interval_secs,
            cron_expr,
            run_at,
            timezone,
            delete_after_run,
            retry,
            mode,
            agent,
            target,
            executor,
            workspace,
            prompt,
            deliver_channel,
            deliver_target,
            deliver_target_type,
        } => {
            let cron_mode = if mode == "coordinator" {
                CronMode::Coordinator
            } else {
                CronMode::Dispatch
            };
            let sched_kind = schedule_kind.as_deref().map(|s| match s {
                "cron" => CronScheduleKind::Cron,
                "once" => CronScheduleKind::Once,
                _ => CronScheduleKind::Interval,
            });
            post_json(
                api_url,
                "/v1/cron",
                &serde_json::json!({
                    "name": name,
                    "schedule_kind": sched_kind,
                    "interval_secs": interval_secs,
                    "cron_expr": cron_expr,
                    "run_at": run_at,
                    "timezone": timezone,
                    "delete_after_run": delete_after_run,
                    "retry_max_attempts": retry,
                    "mode": cron_mode,
                    "agent_id": agent,
                    "target_id": target,
                    "executor": executor,
                    "workspace_path": workspace,
                    "prompt": prompt,
                    "delivery_channel_id": deliver_channel,
                    "delivery_target_id": deliver_target,
                    "delivery_target_type": deliver_target_type,
                }),
            )
            .await?
        }
        CronAction::Run { job } => {
            post_json(api_url, &format!("/v1/cron/{job}/run"), &serde_json::json!({})).await?
        }
        CronAction::Runs { job } => get_json(api_url, &format!("/v1/cron/{job}/runs")).await?,
        CronAction::Toggle { job, enabled } => {
            post_json(
                api_url,
                &format!("/v1/cron/{job}/toggle"),
                &serde_json::json!({ "enabled": enabled }),
            )
            .await?
        }
        CronAction::Delete { job } => delete_json(api_url, &format!("/v1/cron/{job}")).await?,
    };
    println!("{}", serde_json::to_string_pretty(&resp)?);
    Ok(())
}

fn percent_encode(input: &str) -> String {
    let mut out = String::with_capacity(input.len() * 3);
    for b in input.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

async fn decode_api_response(resp: reqwest::Response) -> Result<serde_json::Value> {
    let status = resp.status();
    let text = resp.text().await?;
    let parsed: serde_json::Value = serde_json::from_str(&text)
        .unwrap_or_else(|_| serde_json::json!({ "ok": status.is_success(), "raw": text }));
    if !status.is_success() || parsed.get("ok").and_then(|v| v.as_bool()) == Some(false) {
        let msg = parsed
            .get("error")
            .and_then(|v| v.as_str())
            .map(str::to_string)
            .unwrap_or_else(|| format!("daemon returned HTTP {status}: {}", text.trim()));
        bail!("{msg}");
    }
    Ok(parsed)
}

fn build_http_client(endpoint: &str, timeout: Option<Duration>) -> Result<reqwest::Client> {
    let mut builder = reqwest::Client::builder();
    if let Some(t) = timeout {
        builder = builder.timeout(t);
    }
    #[cfg(unix)]
    if let Some(sock_path) = endpoint.strip_prefix("unix://") {
        builder = builder.unix_socket(sock_path);
    }
    Ok(builder.build()?)
}

fn build_request_url(endpoint: &str, path: &str) -> String {
    if endpoint.starts_with("unix://") {
        format!("http://localhost{path}")
    } else {
        format!("{}{}", endpoint.trim_end_matches('/'), path)
    }
}

async fn get_json(api_url: &str, path: &str) -> Result<serde_json::Value> {
    let url = build_request_url(api_url, path);
    let resp = build_http_client(api_url, None)?
        .get(&url)
        .send()
        .await
        .with_context(|| daemon_unreachable_hint(api_url))?;
    decode_api_response(resp).await
}

async fn get_json_with_timeout(
    api_url: &str,
    path: &str,
    timeout: Duration,
) -> Result<serde_json::Value> {
    let url = build_request_url(api_url, path);
    let client = build_http_client(api_url, Some(timeout))?;
    let resp = client.get(&url).send().await?;
    decode_api_response(resp).await
}

async fn post_json(
    api_url: &str,
    path: &str,
    body: &serde_json::Value,
) -> Result<serde_json::Value> {
    let url = build_request_url(api_url, path);
    let resp = build_http_client(api_url, None)?
        .post(&url)
        .json(body)
        .send()
        .await
        .with_context(|| daemon_unreachable_hint(api_url))?;
    decode_api_response(resp).await
}

async fn patch_json(
    api_url: &str,
    path: &str,
    body: &serde_json::Value,
) -> Result<serde_json::Value> {
    let url = build_request_url(api_url, path);
    let resp = build_http_client(api_url, None)?
        .patch(&url)
        .json(body)
        .send()
        .await
        .with_context(|| daemon_unreachable_hint(api_url))?;
    decode_api_response(resp).await
}

async fn delete_json(api_url: &str, path: &str) -> Result<serde_json::Value> {
    let url = build_request_url(api_url, path);
    let resp = build_http_client(api_url, None)?
        .delete(&url)
        .send()
        .await
        .with_context(|| daemon_unreachable_hint(api_url))?;
    decode_api_response(resp).await
}

fn daemon_unreachable_hint(api_url: &str) -> String {
    format!(
        "cannot reach AdeckDaemon daemon at {api_url} (is it running? Try `adeck-daemon start` or `adeck-daemon status`)"
    )
}

fn run_schema() -> Result<()> {
    let cmd = Cli::command();
    let out = build_cli_schema(&cmd);
    println!("{}", serde_json::to_string_pretty(&out)?);
    Ok(())
}

fn serialize_clap_command(cmd: &clap::Command) -> serde_json::Value {
    let args: Vec<serde_json::Value> = cmd
        .get_arguments()
        .filter(|a| !a.is_hide_set() && a.get_id().as_str() != "help" && a.get_id().as_str() != "version")
        .map(|a| {
            serde_json::json!({
                "id": a.get_id().as_str(),
                "long": a.get_long(),
                "short": a.get_short().map(|c| c.to_string()),
                "positional": a.is_positional(),
                "required": a.is_required_set(),
                "env": a.get_env().and_then(|v| v.to_str()),
                "default_values": a.get_default_values().iter().filter_map(|v| v.to_str()).collect::<Vec<_>>(),
                "help": a.get_help().map(|h| h.to_string()),
            })
        })
        .collect();
    let subcommands: Vec<serde_json::Value> = cmd
        .get_subcommands()
        .filter(|s| !s.is_hide_set() && s.get_name() != "help")
        .map(serialize_clap_command)
        .collect();
    let aliases: Vec<&str> = cmd.get_visible_aliases().collect();
    serde_json::json!({
        "name": cmd.get_name(),
        "aliases": aliases,
        "about": cmd.get_about().map(|a| a.to_string()),
        "args": args,
        "subcommands": subcommands,
    })
}

fn build_cli_schema(cmd: &clap::Command) -> serde_json::Value {
    serde_json::json!({
        "ok": true,
        "service": "adeck-daemon",
        "version": env!("CARGO_PKG_VERSION"),
        "output_contract": {
            "default_format": "json",
            "streaming_format": "ndjson",
            "logs_stream": "stderr",
            "error_envelope": {
                "ok": false,
                "error": "<message>",
                "error_code": "daemon_unreachable|not_found|invalid_json|timeout|command_failed",
                "hint": "<actionable recovery guidance>",
                "next_commands": ["<suggested commands>"]
            }
        },
        "recommended_usage": "Operate and configure AdeckDaemon via an AI Agent (Claude Code, Codex, OpenCode, Cursor, or Adeck Mac). All subcommands emit structured JSON by default.",
        "agent_workflows": [
            {
                "goal": "Check daemon health and configured resources",
                "commands": ["adeck-daemon status", "adeck-daemon doctor"]
            },
            {
                "goal": "Start or restart the headless engine in background",
                "commands": ["adeck-daemon start", "adeck-daemon restart", "adeck-daemon logs -n 50"]
            },
            {
                "goal": "Bind a Feishu / Lark bot via lark-cli profile",
                "commands": [
                    "adeck-daemon channel add-feishu --name \"My Feishu Bot\" --profile adeck-adeck-daemon-feishu --brand feishu",
                    "adeck-daemon channel list"
                ]
            },
            {
                "goal": "Bind a WeChat Claw bot non-blockingly from an Agent",
                "commands": [
                    "adeck-daemon channel login-wechat --name \"WeChat Claw\" --no-wait",
                    "adeck-daemon channel poll-wechat --channel <id> --base-url <base_url> --qrcode <qrcode>"
                ]
            },
            {
                "goal": "Add a remote SSH devbox target and inject hooks",
                "commands": [
                    "adeck-daemon target add devbox --host <host> --user <user> --auto-connect",
                    "adeck-daemon target probe devbox",
                    "adeck-daemon target inject devbox"
                ]
            },
            {
                "goal": "Create a recurring Cron task",
                "commands": [
                    "adeck-daemon cron add daily-summary --schedule-kind cron --cron-expr \"0 9 * * 1-5\" --workspace /path/to/repo --prompt \"Summarize yesterday's commits\""
                ]
            }
        ],
        "cli": serialize_clap_command(cmd)
    })
}

async fn run_bare_welcome(api_url: &str, as_json: bool) -> Result<()> {
    let cfg = EngineConfig::from_env();
    let health = get_json_with_timeout(api_url, "/v1/health", Duration::from_millis(600))
        .await
        .ok();
    let running = health.as_ref().and_then(|v| v["ok"].as_bool()).unwrap_or(false);

    if as_json {
        let next_commands: Vec<&str> = if running {
            vec!["adeck-daemon status", "adeck-daemon schema", "adeck-daemon doctor"]
        } else {
            vec!["adeck-daemon start", "adeck-daemon status", "adeck-daemon schema"]
        };
        println!(
            "{}",
            serde_json::to_string_pretty(&serde_json::json!({
                "ok": true,
                "service": "adeck-daemon",
                "version": env!("CARGO_PKG_VERSION"),
                "running": running,
                "api_url": api_url,
                "data_dir": cfg.data_dir,
                "output_format": "json_default",
                "recommended_usage": "Use an AI Agent (Claude Code, Codex, OpenCode, Cursor, or Adeck Mac) to operate and configure AdeckDaemon via CLI or natural language. Run `adeck-daemon schema` for the full machine-readable command spec.",
                "health": health,
                "next_commands": next_commands,
                "quick_commands": [
                    "adeck-daemon status",
                    "adeck-daemon schema",
                    "adeck-daemon start",
                    "adeck-daemon stop",
                    "adeck-daemon restart",
                    "adeck-daemon logs",
                    "adeck-daemon doctor",
                    "adeck-daemon ask \"<prompt>\"",
                    "adeck-daemon events --limit 20",
                    "adeck-daemon --help"
                ]
            }))?
        );
        return Ok(());
    }

    println!("{}", render_bare_welcome(api_url, health.as_ref()));
    Ok(())
}

fn render_bare_welcome(api_url: &str, health: Option<&serde_json::Value>) -> String {
    let version = env!("CARGO_PKG_VERSION");
    let status_line = if let Some(h) = health.filter(|v| v["ok"].as_bool() == Some(true)) {
        let pid = h["pid"].as_u64().unwrap_or(0);
        let targets = h["target_count"].as_u64().unwrap_or(0);
        let channels = h["channel_count"].as_u64().unwrap_or(0);
        let dispatches = h["active_dispatches"].as_u64().unwrap_or(0);
        let attentions = h["open_attentions"].as_u64().unwrap_or(0);
        format!(
            "Running (pid {pid}) at {api_url} · {targets} target(s), {channels} channel(s), {dispatches} active dispatch(es), {attentions} pending approval(s)"
        )
    } else {
        format!("Stopped (not reachable at {api_url}) — run `adeck-daemon start` to launch in background")
    };

    format!(
        "\
AdeckDaemon v{version} — Headless Rust Agent Orchestration Engine
Status: {status_line}

Recommended: Use & configure AdeckDaemon through your AI Agent
  You don't need to memorize CLI flags — let Claude Code, Codex, OpenCode,
  Cursor, or Adeck Mac configure and drive `adeck-daemon` for you:
    • \"Check adeck-daemon status and help me bind my Feishu or WeChat bot\"
    • \"Add my remote devbox SSH target to adeck-daemon and inject hooks\"
    • \"Create a daily 9:00 cron task in adeck-daemon to summarize repo changes\"
  All subcommands output structured JSON by default for Agents (pass `--text` for human view).

Essential CLI commands:
  adeck-daemon status [--text]        Inspect daemon health, channels, targets & approvals
  adeck-daemon schema                 Dump full machine-readable CLI schema & Agent recipes
  adeck-daemon start | stop | restart Manage background daemon lifecycle
  adeck-daemon logs [-n 80] [-f]      View or follow daemon logs (JSON / NDJSON)
  adeck-daemon doctor                 Check local environment & installed CLI agents
  adeck-daemon ask \"<prompt>\"         Send a one-shot prompt to AdeckDaemon
  adeck-daemon events [--limit N]     Stream live daemon events as NDJSON
  adeck-daemon channel list           Manage Feishu / WeChat / Webhook bot channels
  adeck-daemon target list            Manage local & SSH execution targets
  adeck-daemon --help                 Show full command & subcommand reference"
    )
}

async fn run_status(api_url: &str, as_json: bool) -> Result<()> {
    let cfg = EngineConfig::from_env();
    let pid_path = cfg.data_dir.join("adeck-daemon.pid");
    let pid_file_value = std::fs::read_to_string(&pid_path)
        .ok()
        .and_then(|s| s.trim().parse::<u32>().ok());

    let health = get_json_with_timeout(api_url, "/v1/health", Duration::from_secs(2))
        .await
        .ok();
    let running = health.as_ref().and_then(|v| v["ok"].as_bool()).unwrap_or(false);

    if !running {
        if as_json {
            println!(
                "{}",
                serde_json::to_string_pretty(&serde_json::json!({
                    "ok": true,
                    "running": false,
                    "api_url": api_url,
                    "data_dir": cfg.data_dir,
                    "control_socket": cfg.control_socket_path,
                    "control_socket_exists": cfg.control_socket_path.exists(),
                    "pid_file": pid_file_value,
                    "hint": "Run `adeck-daemon start` (background) or `adeck-daemon serve` (foreground).",
                    "next_commands": ["adeck-daemon start", "adeck-daemon doctor", "adeck-daemon schema"]
                }))?
            );
        } else {
            println!("AdeckDaemon Status: STOPPED");
            println!("  API URL:        {api_url}");
            println!("  Data Dir:       {}", cfg.data_dir.display());
            println!("  Control Socket: {}", cfg.control_socket_path.display());
            if let Some(pid) = pid_file_value {
                println!("  Last PID File:  {pid} (stale or shutting down)");
            }
            println!();
            println!("Next steps:");
            println!("  adeck-daemon start       Start the headless daemon in the background");
            println!("  adeck-daemon doctor      Check environment and installed CLI agents");
        }
        return Ok(());
    }

    let health = health.unwrap();
    let channels_resp = get_json_with_timeout(api_url, "/v1/channels", Duration::from_secs(2))
        .await
        .ok();
    let targets_resp = get_json_with_timeout(api_url, "/v1/targets", Duration::from_secs(2))
        .await
        .ok();
    let cloud_resp = get_json_with_timeout(api_url, "/v1/cloud/status", Duration::from_secs(2))
        .await
        .ok();
    let remote_host_resp =
        get_json_with_timeout(api_url, "/v1/remote-host/status", Duration::from_secs(2))
            .await
            .ok();
    let cloud_obj = cloud_resp
        .as_ref()
        .and_then(|v| v.get("cloud"))
        .filter(|c| c["available"].as_bool().unwrap_or(false))
        .cloned();
    let edition = health["edition"]
        .as_str()
        .unwrap_or(if cloud_obj.is_some() {
            "Official"
        } else {
            "Standalone"
        });
    let saved_standalone = crate::standalone_remote::load_credentials(&cfg.data_dir);

    if as_json {
        let channels = channels_resp
            .as_ref()
            .and_then(|v| v.get("channels"))
            .cloned()
            .unwrap_or_else(|| serde_json::json!([]));
        let targets = targets_resp
            .as_ref()
            .and_then(|v| v.get("targets"))
            .cloned()
            .unwrap_or_else(|| serde_json::json!([]));
        let mut next_commands: Vec<&str> = Vec::new();
        if channels.as_array().map(|a| a.is_empty()).unwrap_or(true) {
            next_commands.push("adeck-daemon channel add-feishu --name \"Feishu Bot\" --profile adeck-adeck-daemon-feishu");
            next_commands.push("adeck-daemon channel login-wechat --name \"WeChat Claw\" --no-wait");
        }
        if health["open_attentions"].as_u64().unwrap_or(0) > 0 {
            next_commands.push("adeck-daemon attention list");
        }
        if next_commands.is_empty() {
            next_commands.push("adeck-daemon schema");
        }

        println!(
            "{}",
            serde_json::to_string_pretty(&serde_json::json!({
                "ok": true,
                "running": true,
                "edition": edition,
                "api_url": api_url,
                "data_dir": cfg.data_dir,
                "health": health,
                "channels": channels,
                "targets": targets,
                "cloud": cloud_obj.unwrap_or(serde_json::Value::Null),
                "remote_host": remote_host_resp.unwrap_or(serde_json::Value::Null),
                "standalone_remote": saved_standalone.as_ref().map(|c| serde_json::json!({
                    "server_url": c.server_url,
                    "username": c.username,
                    "device_name": c.device_name,
                })).unwrap_or(serde_json::Value::Null),
                "next_commands": next_commands,
            }))?
        );
        return Ok(());
    }

    let version = health["version"].as_str().unwrap_or(env!("CARGO_PKG_VERSION"));
    let pid = health["pid"].as_u64().unwrap_or(0);
    let policy = health["permission_policy"].as_str().unwrap_or("-");
    let dispatches = health["active_dispatches"].as_u64().unwrap_or(0);
    let attentions = health["open_attentions"].as_u64().unwrap_or(0);
    let clis: Vec<&str> = health["local_clis"]
        .as_array()
        .map(|arr| arr.iter().filter_map(|v| v.as_str()).collect())
        .unwrap_or_default();

    println!("AdeckDaemon Status: RUNNING");
    println!("  Version:           v{version} ({edition}, pid {pid})");
    println!("  API URL:           {api_url}");
    println!(
        "  Control Socket:    {}",
        health["control_socket"]
            .as_str()
            .unwrap_or(&cfg.control_socket_path.display().to_string())
    );
    println!("  Permission Policy: {policy}");
    println!(
        "  Installed CLIs:    {}",
        if clis.is_empty() {
            "none detected".to_string()
        } else {
            clis.join(", ")
        }
    );
    println!("  Active Dispatches: {dispatches}");
    println!("  Open Approvals:    {attentions}");

    if let Some(targets) = targets_resp.as_ref().and_then(|v| v["targets"].as_array()) {
        println!("\nTargets ({}):", targets.len());
        for t in targets {
            let name = t["name"].as_str().unwrap_or("-");
            let kind = t["kind"].as_str().unwrap_or("-");
            let status = t["status"].as_str().unwrap_or("-");
            println!("  • {name} ({kind}) — {status}");
        }
    }

    if let Some(channels) = channels_resp.as_ref().and_then(|v| v["channels"].as_array()) {
        println!("\nBot Channels ({}):", channels.len());
        if channels.is_empty() {
            println!("  (none configured — ask your AI Agent to bind Feishu/WeChat, or use `adeck-daemon channel`)");
        } else {
            for ch in channels {
                let name = ch["config"]["bot_name"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .or_else(|| ch["name"].as_str())
                    .unwrap_or("-");
                let kind = ch["kind"].as_str().unwrap_or("-");
                let status = ch["status"].as_str().unwrap_or("-");
                let enabled = ch["enabled"].as_bool().unwrap_or(false);
                let state = if enabled { status } else { "disabled" };
                println!("  • {name} [{kind}] — {state}");
            }
        }
    }

    if let Some(cloud) = cloud_obj {
        let signed_in = cloud["signed_in"].as_bool().unwrap_or(false);
        let server = cloud["server_url"].as_str().unwrap_or("-");
        let cursor = cloud["sync_cursor"].as_i64().unwrap_or(0);
        println!(
            "\nAdeck Cloud: {}",
            if signed_in {
                format!("signed in ({server}, rev {cursor})")
            } else {
                "not signed in".to_string()
            }
        );
    } else if let Some(creds) = saved_standalone {
        let connected = remote_host_resp
            .as_ref()
            .and_then(|v| v["connected"].as_bool())
            .unwrap_or(false);
        let state = if connected { "connected" } else { "disconnected" };
        println!(
            "\nStandalone Remote: {state} ({}, @{}, device {})",
            creds.server_url, creds.username, creds.device_name
        );
    }

    Ok(())
}

async fn run_remote_cmd(api_url: &str, action: RemoteAction, as_json: bool) -> Result<()> {
    let cfg = EngineConfig::from_env();
    match action {
        RemoteAction::Login {
            server,
            username,
            password,
            password_stdin,
            register,
            device_name,
        } => {
            let resolved_password = match (password, password_stdin) {
                (Some(p), _) => p,
                (None, true) => {
                    tokio::task::spawn_blocking(|| {
                        crate::standalone_remote::read_password_prompt("")
                    })
                    .await??
                }
                (None, false) => {
                    let prompt = format!("Password for @{username} on {server}: ");
                    tokio::task::spawn_blocking(move || {
                        crate::standalone_remote::read_password_prompt(&prompt)
                    })
                    .await??
                }
            };
            let creds = crate::standalone_remote::login_standalone(
                &cfg.data_dir,
                crate::standalone_remote::StandaloneLoginParams {
                    server_url: server,
                    username,
                    password: resolved_password,
                    device_name,
                    register_first: register,
                },
            )
            .await?;

            // Notify running daemon to connect immediately if reachable.
            let daemon_notified = post_json(api_url, "/v1/remote-host/reload", &serde_json::json!({}))
                .await
                .is_ok();
            let payload = serde_json::json!({
                "ok": true,
                "server_url": creds.server_url,
                "username": creds.username,
                "device_name": creds.device_name,
                "installation_id": creds.resolved_installation_id(),
                "daemon_notified": daemon_notified,
            });
            emit_output(&payload, as_json, |_| {
                let mut lines = vec![format!(
                    "Signed in to standalone relay {} as @{} (device: {}).",
                    creds.server_url, creds.username, creds.device_name
                )];
                if daemon_notified {
                    lines.push("Notified running adeck-daemon to connect.".to_string());
                } else {
                    lines.push("Start the daemon (`adeck-daemon start` or `adeck-daemon daemon`) to bring this host online.".to_string());
                }
                lines.join("\n")
            })
        }
        RemoteAction::Logout => {
            let data_dir = cfg.data_dir.clone();
            let removed = tokio::task::spawn_blocking(move || {
                crate::standalone_remote::clear_credentials(&data_dir)
            })
            .await??;
            let daemon_notified = post_json(api_url, "/v1/remote-host/reload", &serde_json::json!({}))
                .await
                .is_ok();
            let payload = serde_json::json!({
                "ok": true,
                "removed": removed,
                "daemon_notified": daemon_notified,
            });
            emit_output(&payload, as_json, |_| {
                if removed {
                    "Cleared standalone remote credentials.".to_string()
                } else {
                    "No standalone remote credentials were stored.".to_string()
                }
            })
        }
        RemoteAction::Status => {
            let saved = crate::standalone_remote::load_credentials(&cfg.data_dir);
            let live =
                get_json_with_timeout(api_url, "/v1/remote-host/status", Duration::from_secs(2))
                    .await
                    .ok();
            let payload = serde_json::json!({
                "ok": true,
                "configured": saved.is_some(),
                "account": saved.as_ref().map(|c| serde_json::json!({
                    "server_url": c.server_url,
                    "username": c.username,
                    "device_name": c.device_name,
                    "installation_id": c.resolved_installation_id(),
                })).unwrap_or(serde_json::Value::Null),
                "remote_host": live.clone().unwrap_or(serde_json::Value::Null),
            });
            emit_output(&payload, as_json, |_| {
                if let Some(creds) = saved {
                    let mut lines = vec![
                        "Standalone Remote: configured".to_string(),
                        format!("  Server:      {}", creds.server_url),
                        format!("  Username:    @{}", creds.username),
                        format!("  Device Name: {}", creds.device_name),
                    ];
                    if let Some(status) = live.as_ref() {
                        let connected = status["connected"].as_bool().unwrap_or(false);
                        lines.push(format!(
                            "  Connection:  {}",
                            if connected { "connected" } else { "disconnected" }
                        ));
                        if let Some(err) = status["last_error"].as_str().filter(|s| !s.is_empty()) {
                            lines.push(format!("  Last Error:  {err}"));
                        }
                    } else {
                        lines.push("  Daemon:      not running".to_string());
                    }
                    lines.join("\n")
                } else {
                    "Standalone Remote: not configured\n  Run: adeck-daemon remote login --server https://relay.example.com --username <user>".to_string()
                }
            })
        }
    }
}

async fn start_daemon_inner(
    endpoint: &str,
    http_bind: Option<String>,
    permission_policy: Option<String>,
) -> Result<serde_json::Value> {
    let cfg = EngineConfig::from_env();
    let logs_dir = cfg.logs_dir();
    let log_file = cfg.log_file_path();

    if let Ok(health) = get_json_with_timeout(endpoint, "/v1/health", Duration::from_millis(600)).await
        && health["ok"].as_bool() == Some(true)
    {
        let pid = health["pid"].as_u64().unwrap_or(0);
        return Ok(serde_json::json!({
            "ok": true,
            "already_running": true,
            "started": false,
            "pid": pid,
            "endpoint": endpoint,
            "log_file": log_file,
            "next_commands": ["adeck-daemon status"]
        }));
    }

    std::fs::create_dir_all(&logs_dir)?;
    let stdout_file = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_file)?;
    let stderr_file = stdout_file.try_clone()?;

    let exe = std::env::current_exe().context("failed to locate adeck-daemon executable")?;
    let mut cmd = std::process::Command::new(exe);
    cmd.arg("serve");
    if let Some(ref bind) = http_bind {
        cmd.args(["--http-bind", bind]);
    }
    if let Some(ref pol) = permission_policy {
        cmd.args(["--permission-policy", pol]);
    }
    cmd.stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::from(stdout_file))
        .stderr(std::process::Stdio::from(stderr_file));

    let child = cmd.spawn().context("failed to spawn background adeck-daemon daemon")?;
    let spawned_pid = child.id();

    let probe_endpoint = if let Some(ref bind) = http_bind
        && !bind.trim().is_empty()
    {
        if bind.starts_with("http://") || bind.starts_with("https://") {
            bind.clone()
        } else {
            format!("http://{bind}")
        }
    } else {
        endpoint.to_string()
    };

    for _ in 0..25 {
        tokio::time::sleep(Duration::from_millis(200)).await;
        if let Ok(health) =
            get_json_with_timeout(&probe_endpoint, "/v1/health", Duration::from_millis(400)).await
            && health["ok"].as_bool() == Some(true)
        {
            let pid = health["pid"].as_u64().unwrap_or(spawned_pid as u64);
            return Ok(serde_json::json!({
                "ok": true,
                "already_running": false,
                "started": true,
                "pid": pid,
                "endpoint": probe_endpoint,
                "log_file": log_file,
                "next_commands": ["adeck-daemon status", "adeck-daemon logs"]
            }));
        }
    }

    bail!(
        "AdeckDaemon daemon was spawned (pid {spawned_pid}) but did not become healthy at {probe_endpoint}. Check logs with `adeck-daemon logs`."
    );
}

async fn stop_daemon_inner(api_url: &str) -> Result<serde_json::Value> {
    let cfg = EngineConfig::from_env();
    let pid_path = cfg.data_dir.join("adeck-daemon.pid");

    let live_pid = get_json_with_timeout(api_url, "/v1/health", Duration::from_millis(600))
        .await
        .ok()
        .and_then(|v| v["pid"].as_u64())
        .map(|p| p as u32);
    let file_pid = std::fs::read_to_string(&pid_path)
        .ok()
        .and_then(|s| s.trim().parse::<u32>().ok());
    let target_pid = live_pid.or(file_pid);

    let Some(pid) = target_pid else {
        return Ok(serde_json::json!({
            "ok": true,
            "stopped": false,
            "message": "AdeckDaemon daemon is not running.",
            "next_commands": ["adeck-daemon start"]
        }));
    };

    #[cfg(unix)]
    {
        let status = std::process::Command::new("kill")
            .args(["-TERM", &pid.to_string()])
            .status()
            .context("failed to send SIGTERM to adeck-daemon daemon")?;
        if !status.success() && live_pid.is_none() {
            let _ = std::fs::remove_file(&pid_path);
            return Ok(serde_json::json!({
                "ok": true,
                "stopped": false,
                "cleaned_stale_pid": pid,
                "next_commands": ["adeck-daemon start"]
            }));
        }
    }

    for _ in 0..25 {
        tokio::time::sleep(Duration::from_millis(200)).await;
        if get_json_with_timeout(api_url, "/v1/health", Duration::from_millis(300))
            .await
            .is_err()
        {
            #[cfg(unix)]
            {
                // Wait briefly for the exiting daemon process to finish teardown
                // and release its single-instance flock before callers restart it.
                for _ in 0..40 {
                    if unsafe { libc::kill(pid as libc::pid_t, 0) } != 0 {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
            }
            let _ = std::fs::remove_file(&pid_path);
            return Ok(serde_json::json!({
                "ok": true,
                "stopped": true,
                "pid": pid,
                "next_commands": ["adeck-daemon start"]
            }));
        }
    }

    bail!("timed out waiting for AdeckDaemon daemon (pid {pid}) to exit");
}

async fn run_logs(lines: usize, follow: bool, err: bool, as_json: bool) -> Result<()> {
    let cfg = EngineConfig::from_env();
    let stream_name = if err { "stderr" } else { "combined" };
    let unified = cfg.log_file_path();
    let legacy = cfg.logs_dir().join(if err {
        "daemon.stderr.log"
    } else {
        "daemon.stdout.log"
    });
    let path = if unified.exists() || !legacy.exists() {
        unified
    } else {
        legacy
    };
    if !path.exists() {
        let out = serde_json::json!({
            "ok": true,
            "stream": stream_name,
            "path": path,
            "exists": false,
            "total_lines": 0,
            "returned_lines": 0,
            "lines": [],
            "hint": "Start the daemon with `adeck-daemon start` to generate logs."
        });
        return emit_output(&out, as_json, |v| {
            format!("No log file found at {}", v["path"].as_str().unwrap_or(""))
        });
    }

    let content = std::fs::read_to_string(&path)
        .with_context(|| format!("failed to read {}", path.display()))?;
    let all_lines: Vec<&str> = content.lines().collect();
    let start = all_lines.len().saturating_sub(lines);
    let tail = &all_lines[start..];

    if !follow {
        let out = serde_json::json!({
            "ok": true,
            "stream": stream_name,
            "path": path,
            "exists": true,
            "total_lines": all_lines.len(),
            "returned_lines": tail.len(),
            "lines": tail,
        });
        return emit_output(&out, as_json, |_| tail.join("\n"));
    }

    for line in tail {
        if as_json {
            println!(
                "{}",
                serde_json::to_string(&serde_json::json!({
                    "stream": stream_name,
                    "line": line,
                }))?
            );
        } else {
            println!("{line}");
        }
    }

    let mut offset = content.len() as u64;
    let mut partial = String::new();
    loop {
        tokio::time::sleep(Duration::from_millis(400)).await;
        if let Ok(meta) = std::fs::metadata(&path) {
            if meta.len() < offset {
                offset = 0;
                partial.clear();
            }
            if meta.len() > offset {
                use std::io::{Read, Seek, SeekFrom};
                if let Ok(mut file) = std::fs::File::open(&path)
                    && file.seek(SeekFrom::Start(offset)).is_ok()
                {
                    let mut buf = String::new();
                    if file.read_to_string(&mut buf).is_ok() && !buf.is_empty() {
                        offset += buf.len() as u64;
                        if as_json {
                            partial.push_str(&buf);
                            while let Some(nl) = partial.find('\n') {
                                let line = partial[..nl].trim_end_matches('\r').to_string();
                                partial.drain(..=nl);
                                println!(
                                    "{}",
                                    serde_json::to_string(&serde_json::json!({
                                        "stream": stream_name,
                                        "line": line,
                                    }))?
                                );
                            }
                        } else {
                            print!("{buf}");
                        }
                    }
                }
            }
        }
    }
}

async fn run_quick_ask(
    api_url: &str,
    prompt: String,
    session: Option<String>,
    agent: Option<String>,
    coordinator_cli: Option<String>,
    model: Option<String>,
    workspace: Option<String>,
) -> Result<()> {
    let session_id = match session {
        Some(sid) => sid,
        None => {
            let cwd = workspace.or_else(|| {
                std::env::current_dir()
                    .ok()
                    .map(|p| p.display().to_string())
            });
            let title: String = prompt.chars().take(48).collect();
            let created = post_json(
                api_url,
                "/v1/sessions",
                &serde_json::json!({
                    "title": title,
                    "agent_id": agent,
                    "default_workspace": cwd,
                    "default_executor": coordinator_cli,
                    "channel_kind": "cli",
                }),
            )
            .await?;
            created["session"]["id"]
                .as_str()
                .context("failed to create CLI session")?
                .to_string()
        }
    };

    let resp = post_json(
        api_url,
        &format!("/v1/sessions/{session_id}/turns"),
        &serde_json::json!({
            "prompt": prompt,
            "agent_id": agent,
            "coordinator_cli": coordinator_cli,
            "model": model,
        }),
    )
    .await?;
    println!("{}", serde_json::to_string_pretty(&resp)?);
    Ok(())
}

fn parse_sse_frame(frame: &str) -> Option<serde_json::Value> {
    let mut seq: Option<i64> = None;
    let mut event_name: Option<String> = None;
    let mut data_lines: Vec<&str> = Vec::new();
    for raw_line in frame.lines() {
        let line = raw_line.trim_end_matches('\r');
        if line.is_empty() || line.starts_with(':') {
            continue;
        }
        if let Some(rest) = line.strip_prefix("id:") {
            seq = rest.trim().parse::<i64>().ok();
        } else if let Some(rest) = line.strip_prefix("event:") {
            event_name = Some(rest.trim().to_string());
        } else if let Some(rest) = line.strip_prefix("data:") {
            data_lines.push(rest.trim_start());
        }
    }
    if data_lines.is_empty() && event_name.is_none() {
        return None;
    }
    let joined = data_lines.join("\n");
    let data = serde_json::from_str::<serde_json::Value>(&joined)
        .unwrap_or_else(|_| serde_json::Value::String(joined));
    Some(serde_json::json!({
        "seq": seq,
        "event": event_name,
        "data": data,
    }))
}

async fn run_events(
    api_url: &str,
    since: i64,
    limit: Option<usize>,
    as_json: bool,
) -> Result<()> {
    let url = build_request_url(api_url, &format!("/v1/events/stream?since_seq={since}"));
    let mut resp = build_http_client(api_url, None)?
        .get(&url)
        .send()
        .await
        .with_context(|| daemon_unreachable_hint(api_url))?;
    if !resp.status().is_success() {
        bail!("event stream returned HTTP {}", resp.status());
    }
    let mut buffer = String::new();
    let mut emitted = 0usize;
    while let Some(chunk) = resp.chunk().await? {
        if let Ok(text) = std::str::from_utf8(&chunk) {
            if !as_json {
                print!("{text}");
                continue;
            }
            buffer.push_str(text);
            while let Some(idx) = buffer.find("\n\n") {
                let frame = buffer[..idx].to_string();
                buffer.drain(..idx + 2);
                if let Some(ev) = parse_sse_frame(&frame) {
                    println!("{}", serde_json::to_string(&ev)?);
                    emitted += 1;
                    if let Some(max) = limit
                        && emitted >= max
                    {
                        return Ok(());
                    }
                }
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod cli_tests {
    use super::*;

    #[test]
    fn bare_invocation_parses_without_error_and_renders_agent_guidance() {
        let cli = Cli::try_parse_from(["adeck-daemon"]).unwrap();
        assert!(cli.command.is_none());
        let banner = render_bare_welcome("http://127.0.0.1:7420", None);
        assert!(banner.contains("AI Agent"));
        assert!(banner.contains("adeck-daemon status"));
        assert!(banner.contains("adeck-daemon schema"));
    }

    #[test]
    fn parses_essential_cli_commands_and_aliases() {
        let st = Cli::try_parse_from(["adeck-daemon", "status", "--json"]).unwrap();
        assert!(st.json);
        assert!(matches!(st.command, Some(Commands::Status)));
        assert_eq!(st.effective_format(false), OutputFormat::Json);

        let st_default = Cli::try_parse_from(["adeck-daemon", "status"]).unwrap();
        assert_eq!(st_default.effective_format(false), OutputFormat::Json);

        let st_text = Cli::try_parse_from(["adeck-daemon", "status", "--text"]).unwrap();
        assert_eq!(st_text.effective_format(false), OutputFormat::Text);

        let st_alias = Cli::try_parse_from(["adeck-daemon", "st"]).unwrap();
        assert!(matches!(st_alias.command, Some(Commands::Status)));

        let schema = Cli::try_parse_from(["adeck-daemon", "schema"]).unwrap();
        assert!(matches!(schema.command, Some(Commands::Schema)));

        let start = Cli::try_parse_from(["adeck-daemon", "start"]).unwrap();
        assert!(matches!(start.command, Some(Commands::Start { .. })));

        let stop = Cli::try_parse_from(["adeck-daemon", "stop"]).unwrap();
        assert!(matches!(stop.command, Some(Commands::Stop)));

        let restart = Cli::try_parse_from(["adeck-daemon", "restart"]).unwrap();
        assert!(matches!(restart.command, Some(Commands::Restart { .. })));

        let logs = Cli::try_parse_from(["adeck-daemon", "logs", "-n", "25", "-f"]).unwrap();
        assert!(matches!(
            logs.command,
            Some(Commands::Logs {
                lines: 25,
                follow: true,
                err: false
            })
        ));

        let ask = Cli::try_parse_from(["adeck-daemon", "ask", "check repo status"]).unwrap();
        assert!(matches!(ask.command, Some(Commands::Ask { .. })));

        let events =
            Cli::try_parse_from(["adeck-daemon", "events", "--since", "10", "--limit", "5"]).unwrap();
        assert!(matches!(
            events.command,
            Some(Commands::Events {
                since: 10,
                limit: Some(5)
            })
        ));

        let ch_enable = Cli::try_parse_from(["adeck-daemon", "channel", "enable", "ch-1"]).unwrap();
        assert!(matches!(
            ch_enable.command,
            Some(Commands::Channel {
                action: ChannelAction::Enable { .. }
            })
        ));

        let hub_health = Cli::try_parse_from(["adeck-daemon", "hub", "health"]).unwrap();
        assert!(matches!(
            hub_health.command,
            Some(Commands::Hub {
                action: HubAction::Health
            })
        ));

        let hub_discover = Cli::try_parse_from(["adeck-daemon", "hub", "discover"]).unwrap();
        assert!(matches!(
            hub_discover.command,
            Some(Commands::Hub {
                action: HubAction::Discover
            })
        ));

        let ch_wechat = Cli::try_parse_from([
            "adeck-daemon",
            "channel",
            "login-wechat",
            "--name",
            "WeChat Claw",
            "--no-wait",
        ])
        .unwrap();
        assert!(matches!(
            ch_wechat.command,
            Some(Commands::Channel {
                action: ChannelAction::LoginWechat { no_wait: true, .. }
            })
        ));

        let remote_login = Cli::try_parse_from([
            "adeck-daemon",
            "remote",
            "login",
            "--server",
            "https://relay.example.com",
            "--username",
            "alice",
            "--register",
        ])
        .unwrap();
        assert!(matches!(
            remote_login.command,
            Some(Commands::Remote {
                action: RemoteAction::Login { register: true, .. }
            })
        ));

        let remote_status = Cli::try_parse_from(["adeck-daemon", "remote", "status"]).unwrap();
        assert!(matches!(
            remote_status.command,
            Some(Commands::Remote {
                action: RemoteAction::Status
            })
        ));

        let remote_logout = Cli::try_parse_from(["adeck-daemon", "remote", "logout"]).unwrap();
        assert!(matches!(
            remote_logout.command,
            Some(Commands::Remote {
                action: RemoteAction::Logout
            })
        ));

        let agent_add = Cli::try_parse_from([
            "adeck-daemon",
            "agent",
            "create",
            "tester",
            "--title",
            "Tester",
            "--effort",
            "high",
            "--permission-mode",
            "fullAccess",
            "--disabled",
        ])
        .unwrap();
        assert!(matches!(
            agent_add.command,
            Some(Commands::Agent {
                action: AgentAction::Add {
                    disabled: true,
                    effort: Some(_),
                    permission_mode: Some(_),
                    ..
                }
            })
        ));

        let agent_update = Cli::try_parse_from([
            "adeck-daemon",
            "agent",
            "update",
            "tester",
            "--title",
            "QA Tester",
            "--clear-model",
            "--enable",
        ])
        .unwrap();
        assert!(matches!(
            agent_update.command,
            Some(Commands::Agent {
                action: AgentAction::Update {
                    clear_model: true,
                    enable: true,
                    ..
                }
            })
        ));
    }

    #[test]
    fn merge_agent_update_preserves_unspecified_fields_and_clears_requested() {
        let existing = serde_json::json!({
            "id": "tester",
            "name": "tester",
            "title": "Tester",
            "description": "Runs tests",
            "system_prompt": "Keep prompt",
            "soul": "Thorough",
            "default_target_id": "local",
            "default_executor": "claude",
            "default_model": "opus",
            "default_reasoning_effort": "high",
            "default_permission_mode": "fullAccess",
            "default_workspace": "/tmp/repo",
            "enabled": true
        });
        let merged = merge_agent_update_payload(
            &existing,
            Some("QA Tester".into()),
            None,
            None,
            None,
            None,
            None,
            None,
            None,
            None,
            None,
            Some(false),
            false,
            true,
            false,
            false,
            true,
        )
        .unwrap();
        assert_eq!(merged["name"], "tester");
        assert_eq!(merged["title"], "QA Tester");
        assert_eq!(merged["system_prompt"], "Keep prompt");
        assert_eq!(merged["default_executor"], "claude");
        assert!(merged["default_model"].is_null());
        assert!(merged["default_workspace"].is_null());
        assert_eq!(merged["enabled"], false);
    }

    #[test]
    fn schema_and_sse_parser_emit_valid_agent_json() {
        let schema = build_cli_schema(&Cli::command());
        assert_eq!(schema["ok"], true);
        assert_eq!(schema["output_contract"]["default_format"], "json");
        assert!(schema["cli"]["subcommands"].as_array().unwrap().len() >= 15);
        assert!(schema["agent_workflows"].as_array().unwrap().len() >= 5);

        let ev = parse_sse_frame("id: 42\nevent: dispatch.finished\ndata: {\"ok\":true}\n")
            .expect("should parse SSE frame");
        assert_eq!(ev["seq"], 42);
        assert_eq!(ev["event"], "dispatch.finished");
        assert_eq!(ev["data"]["ok"], true);
        assert!(parse_sse_frame(": ping\n").is_none());
    }

    #[test]
    fn bridge_command_parses_payload_without_clashing_with_global_json() {
        let explicit = Cli::try_parse_from([
            "adeck-daemon",
            "bridge",
            "list_targets",
            "--payload",
            "{}",
        ])
        .unwrap();
        assert!(!explicit.json);
        assert!(matches!(
            explicit.command,
            Some(Commands::Bridge {
                ref tool,
                ref payload,
            }) if tool == "list_targets" && payload == "{}"
        ));

        let default_payload =
            Cli::try_parse_from(["adeck-daemon", "bridge", "list_targets"]).unwrap();
        assert!(matches!(
            default_payload.command,
            Some(Commands::Bridge {
                ref tool,
                ref payload,
            }) if tool == "list_targets" && payload == "{}"
        ));

        let with_global_json = Cli::try_parse_from([
            "adeck-daemon",
            "bridge",
            "list_targets",
            "--json",
            "--payload",
            r#"{"session_id":"s1"}"#,
        ])
        .unwrap();
        assert!(with_global_json.json);
        assert!(matches!(
            with_global_json.command,
            Some(Commands::Bridge {
                ref tool,
                ref payload,
            }) if tool == "list_targets" && payload == r#"{"session_id":"s1"}"#
        ));

        let status_json = Cli::try_parse_from(["adeck-daemon", "status", "--json"]).unwrap();
        assert!(status_json.json);
        assert!(matches!(status_json.command, Some(Commands::Status)));
        assert_eq!(status_json.effective_format(false), OutputFormat::Json);
    }
}
