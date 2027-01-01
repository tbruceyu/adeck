use std::path::Path;
use std::sync::Mutex;

use anyhow::{Context, Result, bail};
use chrono::{DateTime, Utc};
use rusqlite::{Connection, OptionalExtension, params};
use uuid::Uuid;

use crate::isolation::{hash_lease_token, session_home_digest};
use crate::models::*;

/// Single-database SQLite WAL durable state store for AdeckDaemon.
pub struct StateStore {
    pub(crate) conn: Mutex<Connection>,
}

impl StateStore {
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let conn = Connection::open(path)
            .with_context(|| format!("failed to open SQLite database at {}", path.display()))?;
        let store = Self {
            conn: Mutex::new(conn),
        };
        store.configure_and_migrate()?;
        store.ensure_local_target()?;
        let (defaults_cfg, _) = crate::bot_defaults::load_default_bots_config(path.parent());
        store.ensure_default_agents(&defaults_cfg)?;
        Ok(store)
    }

    pub fn open_in_memory() -> Result<Self> {
        let conn = Connection::open_in_memory()?;
        let store = Self {
            conn: Mutex::new(conn),
        };
        store.configure_and_migrate()?;
        store.ensure_local_target()?;
        store.ensure_default_agents(crate::bot_defaults::embedded_default_bots_config())?;
        Ok(store)
    }

    fn configure_and_migrate(&self) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA foreign_keys = ON;
            PRAGMA busy_timeout = 5000;

            CREATE TABLE IF NOT EXISTS targets (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL UNIQUE,
                kind TEXT NOT NULL,
                host TEXT NOT NULL,
                user TEXT,
                port INTEGER,
                identity_file TEXT,
                auth_socket TEXT,
                inject_mode TEXT NOT NULL DEFAULT 'both',
                auto_connect INTEGER NOT NULL DEFAULT 0,
                remote_socket_path TEXT,
                status TEXT NOT NULL DEFAULT 'disconnected',
                last_error TEXT,
                capabilities_json TEXT NOT NULL DEFAULT '{}',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS channels (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL UNIQUE,
                kind TEXT NOT NULL,
                enabled INTEGER NOT NULL DEFAULT 1,
                config_json TEXT NOT NULL DEFAULT '{}',
                agent_id TEXT,
                default_target_id TEXT,
                default_executor TEXT,
                status TEXT NOT NULL DEFAULT 'configured',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS sessions (
                id TEXT PRIMARY KEY,
                session_key TEXT NOT NULL UNIQUE,
                channel_id TEXT,
                channel_kind TEXT NOT NULL,
                agent_id TEXT,
                reply_target_json TEXT NOT NULL DEFAULT '{}',
                title TEXT NOT NULL DEFAULT '',
                runtime_home_digest TEXT NOT NULL,
                default_target_id TEXT,
                default_workspace TEXT,
                default_executor TEXT,
                coordinator_cli_session_id TEXT,
                active_project_id TEXT,
                state TEXT NOT NULL DEFAULT 'active',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS session_route_aliases (
                route_key TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                created_at TEXT NOT NULL,
                FOREIGN KEY (session_id) REFERENCES sessions(id) ON DELETE CASCADE
            );
            CREATE INDEX IF NOT EXISTS idx_session_route_aliases_session
                ON session_route_aliases(session_id);

            CREATE TABLE IF NOT EXISTS messages (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                turn_id TEXT,
                role TEXT NOT NULL,
                content TEXT NOT NULL,
                metadata_json TEXT NOT NULL DEFAULT '{}',
                created_at TEXT NOT NULL,
                FOREIGN KEY (session_id) REFERENCES sessions(id) ON DELETE CASCADE
            );
            CREATE INDEX IF NOT EXISTS idx_messages_session_created
                ON messages(session_id, created_at);

            CREATE TABLE IF NOT EXISTS projects (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                title TEXT NOT NULL,
                objective TEXT NOT NULL,
                workspace_path TEXT NOT NULL,
                state TEXT NOT NULL DEFAULT 'planned',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                FOREIGN KEY (session_id) REFERENCES sessions(id) ON DELETE CASCADE
            );

            CREATE TABLE IF NOT EXISTS tickets (
                id TEXT PRIMARY KEY,
                project_id TEXT NOT NULL,
                ticket_key TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                title TEXT NOT NULL,
                prompt TEXT NOT NULL,
                target_id TEXT NOT NULL,
                executor TEXT NOT NULL,
                model TEXT,
                surface TEXT NOT NULL DEFAULT 'headless',
                worktree_policy TEXT NOT NULL DEFAULT 'auto',
                depends_on_json TEXT NOT NULL DEFAULT '[]',
                state TEXT NOT NULL DEFAULT 'planned',
                latest_dispatch_id TEXT,
                summary TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                UNIQUE(project_id, ticket_key),
                FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
            );

            CREATE TABLE IF NOT EXISTS dispatches (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                project_id TEXT,
                ticket_id TEXT,
                target_id TEXT NOT NULL,
                executor TEXT NOT NULL,
                model TEXT,
                surface TEXT NOT NULL DEFAULT 'headless',
                workspace_path TEXT NOT NULL,
                worktree_path TEXT,
                runtime_home_path TEXT NOT NULL,
                tmux_session TEXT,
                cli_session_id TEXT,
                pid INTEGER,
                prompt TEXT NOT NULL,
                attempt INTEGER NOT NULL DEFAULT 1,
                lease_hash TEXT NOT NULL,
                state TEXT NOT NULL DEFAULT 'preparing',
                current_tool TEXT,
                progress_note TEXT,
                stop_reason TEXT,
                exit_code INTEGER,
                summary TEXT,
                diff_stat TEXT,
                modified_files_json TEXT NOT NULL DEFAULT '[]',
                tail_output TEXT,
                last_heartbeat_at TEXT NOT NULL,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                FOREIGN KEY (session_id) REFERENCES sessions(id) ON DELETE CASCADE
            );
            CREATE INDEX IF NOT EXISTS idx_dispatches_session ON dispatches(session_id);
            CREATE INDEX IF NOT EXISTS idx_dispatches_state ON dispatches(state);

            CREATE TABLE IF NOT EXISTS attentions (
                id TEXT PRIMARY KEY,
                session_id TEXT,
                dispatch_id TEXT,
                target_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                title TEXT NOT NULL,
                detail TEXT NOT NULL,
                options_json TEXT NOT NULL DEFAULT '[]',
                payload_json TEXT NOT NULL DEFAULT '{}',
                state TEXT NOT NULL DEFAULT 'open',
                resolution_json TEXT,
                created_at TEXT NOT NULL,
                resolved_at TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_attentions_state ON attentions(state);

            CREATE TABLE IF NOT EXISTS events (
                seq INTEGER PRIMARY KEY AUTOINCREMENT,
                event_type TEXT NOT NULL,
                session_id TEXT,
                dispatch_id TEXT,
                target_id TEXT,
                payload_json TEXT NOT NULL DEFAULT '{}',
                created_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS passive_host_sessions (
                cli_session_id TEXT NOT NULL,
                target_id TEXT NOT NULL,
                target_name TEXT NOT NULL,
                source TEXT NOT NULL,
                cwd TEXT NOT NULL,
                status TEXT NOT NULL,
                last_event TEXT NOT NULL,
                current_tool TEXT,
                tty TEXT,
                updated_at TEXT NOT NULL,
                PRIMARY KEY (target_id, cli_session_id)
            );

            CREATE TABLE IF NOT EXISTS cron_jobs (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL UNIQUE,
                enabled INTEGER NOT NULL DEFAULT 1,
                schedule_kind TEXT NOT NULL DEFAULT 'interval',
                interval_secs INTEGER NOT NULL DEFAULT 3600,
                cron_expr TEXT,
                run_at TEXT,
                timezone TEXT NOT NULL DEFAULT 'local',
                delete_after_run INTEGER NOT NULL DEFAULT 0,
                retry_max_attempts INTEGER NOT NULL DEFAULT 1,
                mode TEXT NOT NULL DEFAULT 'dispatch',
                agent_id TEXT,
                target_id TEXT NOT NULL DEFAULT 'local',
                executor TEXT NOT NULL DEFAULT 'claude',
                workspace_path TEXT NOT NULL,
                prompt TEXT NOT NULL,
                delivery_channel_id TEXT,
                delivery_target_id TEXT,
                delivery_target_type TEXT,
                last_run_at TEXT,
                next_run_at TEXT NOT NULL,
                last_status TEXT,
                last_error TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS cron_runs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                job_id TEXT NOT NULL,
                session_id TEXT,
                status TEXT NOT NULL,
                attempt INTEGER NOT NULL DEFAULT 1,
                duration_ms INTEGER NOT NULL DEFAULT 0,
                output TEXT,
                error TEXT,
                started_at TEXT NOT NULL,
                finished_at TEXT,
                FOREIGN KEY (job_id) REFERENCES cron_jobs(id) ON DELETE CASCADE
            );
            CREATE INDEX IF NOT EXISTS idx_cron_runs_job ON cron_runs(job_id, id DESC);

            CREATE TABLE IF NOT EXISTS agents (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL UNIQUE,
                title TEXT NOT NULL,
                description TEXT NOT NULL DEFAULT '',
                system_prompt TEXT NOT NULL DEFAULT '',
                soul TEXT NOT NULL DEFAULT '',
                default_target_id TEXT,
                default_executor TEXT,
                default_model TEXT,
                default_reasoning_effort TEXT,
                default_permission_mode TEXT,
                default_workspace TEXT,
                delegation_rules_json TEXT NOT NULL DEFAULT '[]',
                enabled INTEGER NOT NULL DEFAULT 1,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS bot_session_counters (
                agent_id TEXT PRIMARY KEY,
                next_seq INTEGER NOT NULL DEFAULT 1
            );

            CREATE TABLE IF NOT EXISTS memories (
                id TEXT PRIMARY KEY,
                scope TEXT NOT NULL DEFAULT 'global',
                agent_id TEXT,
                layer TEXT NOT NULL DEFAULT 'preference',
                status TEXT NOT NULL DEFAULT 'active',
                summary TEXT NOT NULL,
                content TEXT NOT NULL DEFAULT '',
                tags_json TEXT NOT NULL DEFAULT '[]',
                source_agent TEXT,
                source_device TEXT,
                source_session_id TEXT,
                trust_score REAL NOT NULL DEFAULT 1.0,
                pinned INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                deleted_at TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_memories_scope_agent ON memories(scope, agent_id);

            CREATE TABLE IF NOT EXISTS vault_configs (
                id TEXT PRIMARY KEY,
                kind TEXT NOT NULL,
                slug TEXT NOT NULL,
                title TEXT NOT NULL,
                description TEXT NOT NULL DEFAULT '',
                payload_json TEXT NOT NULL DEFAULT '{}',
                secret_redacted INTEGER NOT NULL DEFAULT 1,
                enabled INTEGER NOT NULL DEFAULT 1,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                deleted_at TEXT,
                UNIQUE(kind, slug)
            );
            CREATE INDEX IF NOT EXISTS idx_vault_configs_kind ON vault_configs(kind);

            CREATE TABLE IF NOT EXISTS runtime_settings (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS hub_assets (
                id TEXT PRIMARY KEY,
                kind TEXT NOT NULL,
                slug TEXT NOT NULL,
                title TEXT NOT NULL,
                description TEXT NOT NULL DEFAULT '',
                target_agents_json TEXT NOT NULL DEFAULT '[]',
                local_enabled INTEGER NOT NULL DEFAULT 1,
                sync_scope TEXT NOT NULL DEFAULT 'local_only',
                discovery_state TEXT NOT NULL DEFAULT 'managed',
                source_path TEXT,
                content_sha256 TEXT NOT NULL DEFAULT '',
                base_revision INTEGER NOT NULL DEFAULT 0,
                base_sha256 TEXT,
                payload_json TEXT NOT NULL DEFAULT '{}',
                secret_placeholders_json TEXT NOT NULL DEFAULT '[]',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                deleted_at TEXT,
                UNIQUE(kind, slug)
            );
            CREATE INDEX IF NOT EXISTS idx_hub_assets_kind_scope
                ON hub_assets(kind, sync_scope);

            CREATE TABLE IF NOT EXISTS hub_snapshots (
                id TEXT PRIMARY KEY,
                reason TEXT NOT NULL,
                created_at TEXT NOT NULL,
                file_count INTEGER NOT NULL DEFAULT 0,
                total_bytes INTEGER NOT NULL DEFAULT 0,
                files_json TEXT NOT NULL DEFAULT '[]'
            );
            CREATE INDEX IF NOT EXISTS idx_hub_snapshots_created
                ON hub_snapshots(created_at DESC);

            CREATE TABLE IF NOT EXISTS hub_transcript_whitelist (
                id TEXT PRIMARY KEY,
                project_path TEXT NOT NULL,
                canonical_key TEXT NOT NULL UNIQUE,
                git_fingerprint TEXT,
                display_name TEXT NOT NULL,
                enabled INTEGER NOT NULL DEFAULT 1,
                pinned INTEGER NOT NULL DEFAULT 0,
                include_images INTEGER NOT NULL DEFAULT 1,
                include_videos INTEGER NOT NULL DEFAULT 0,
                include_files INTEGER NOT NULL DEFAULT 1,
                max_image_bytes INTEGER NOT NULL DEFAULT 10485760,
                max_video_bytes INTEGER NOT NULL DEFAULT 52428800,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS hub_settings (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS acp_agents (
                id TEXT PRIMARY KEY,
                display_name TEXT NOT NULL,
                command TEXT NOT NULL,
                args_json TEXT NOT NULL DEFAULT '[]',
                env_json TEXT NOT NULL DEFAULT '{}',
                runtime_home_env TEXT,
                enabled INTEGER NOT NULL DEFAULT 1,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE VIRTUAL TABLE IF NOT EXISTS memories_fts USING fts5(
                id UNINDEXED,
                summary,
                content,
                layer
            );
            CREATE TRIGGER IF NOT EXISTS trg_memories_ai AFTER INSERT ON memories BEGIN
                INSERT INTO memories_fts(id, summary, content, layer)
                VALUES (NEW.id, NEW.summary, NEW.content, NEW.layer);
            END;
            CREATE TRIGGER IF NOT EXISTS trg_memories_ad AFTER DELETE ON memories BEGIN
                DELETE FROM memories_fts WHERE id = OLD.id;
            END;
            CREATE TRIGGER IF NOT EXISTS trg_memories_au AFTER UPDATE ON memories BEGIN
                DELETE FROM memories_fts WHERE id = OLD.id;
                INSERT INTO memories_fts(id, summary, content, layer)
                VALUES (NEW.id, NEW.summary, NEW.content, NEW.layer);
            END;

            CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
                message_id UNINDEXED,
                session_id UNINDEXED,
                content
            );
            CREATE TRIGGER IF NOT EXISTS trg_messages_ai AFTER INSERT ON messages BEGIN
                INSERT INTO messages_fts(message_id, session_id, content)
                VALUES (NEW.id, NEW.session_id, NEW.content);
            END;
            CREATE TRIGGER IF NOT EXISTS trg_messages_ad AFTER DELETE ON messages BEGIN
                DELETE FROM messages_fts WHERE message_id = OLD.id;
            END;
            ",
        )?;
        // Forward-compatible column migrations for existing state.db files.
        for ddl in [
            "ALTER TABLE sessions ADD COLUMN coordinator_cli_session_id TEXT",
            "ALTER TABLE sessions ADD COLUMN agent_id TEXT",
            "ALTER TABLE channels ADD COLUMN agent_id TEXT",
            "ALTER TABLE cron_jobs ADD COLUMN schedule_kind TEXT NOT NULL DEFAULT 'interval'",
            "ALTER TABLE cron_jobs ADD COLUMN cron_expr TEXT",
            "ALTER TABLE cron_jobs ADD COLUMN run_at TEXT",
            "ALTER TABLE cron_jobs ADD COLUMN timezone TEXT NOT NULL DEFAULT 'local'",
            "ALTER TABLE memories ADD COLUMN status TEXT NOT NULL DEFAULT 'active'",
            "ALTER TABLE memories ADD COLUMN tags_json TEXT NOT NULL DEFAULT '[]'",
            "ALTER TABLE memories ADD COLUMN source_agent TEXT",
            "ALTER TABLE memories ADD COLUMN source_device TEXT",
            "ALTER TABLE memories ADD COLUMN source_session_id TEXT",
            "ALTER TABLE memories ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0",
            "ALTER TABLE memories ADD COLUMN deleted_at TEXT",
            "ALTER TABLE cron_jobs ADD COLUMN delete_after_run INTEGER NOT NULL DEFAULT 0",
            "ALTER TABLE cron_jobs ADD COLUMN retry_max_attempts INTEGER NOT NULL DEFAULT 1",
            "ALTER TABLE cron_jobs ADD COLUMN agent_id TEXT",
            "ALTER TABLE cron_jobs ADD COLUMN delivery_channel_id TEXT",
            "ALTER TABLE cron_jobs ADD COLUMN delivery_target_id TEXT",
            "ALTER TABLE cron_jobs ADD COLUMN delivery_target_type TEXT",
            "ALTER TABLE agents ADD COLUMN default_reasoning_effort TEXT",
            "ALTER TABLE agents ADD COLUMN default_permission_mode TEXT",
            "ALTER TABLE agents ADD COLUMN delegation_rules_json TEXT NOT NULL DEFAULT '[]'",
            "UPDATE agents SET default_executor = NULL WHERE id IN ('assistant', 'coder', 'devops') AND default_executor = 'claude' AND default_model IS NULL AND default_workspace IS NULL AND created_at = updated_at",
        ] {
            let _ = conn.execute(ddl, []);
        }
        drop(conn);
        let _ = self.backfill_missing_cron_messages()?;
        Ok(())
    }

    fn ensure_local_target(&self) -> Result<()> {
        if self.get_target("local")?.is_some() {
            return Ok(());
        }
        let now = Utc::now();
        let target = Target {
            id: "local".to_string(),
            name: "local".to_string(),
            kind: TargetKind::Local,
            host: "127.0.0.1".to_string(),
            user: None,
            port: None,
            identity_file: None,
            auth_socket: None,
            inject_mode: InjectMode::Both,
            auto_connect: true,
            remote_socket_path: None,
            status: TargetStatus::Connected,
            last_error: None,
            capabilities: TargetCapabilities::default(),
            created_at: now,
            updated_at: now,
        };
        self.upsert_target(&target)?;
        Ok(())
    }

    fn ensure_default_agents(&self, cfg: &crate::bot_defaults::DefaultBotsConfig) -> Result<()> {
        let now = Utc::now();
        let migrated = self
            .get_runtime_setting("default_bots_v2_migrated")?
            .as_deref()
            == Some("1");

        if !migrated {
            // 1. Prune untouched legacy default bots listed in `legacy_migration`
            //    only when the user has not customized them and nothing references them.
            for legacy_id in &cfg.legacy_migration.prune_untouched_bot_ids {
                if let Some(existing) = self.get_agent(legacy_id)? {
                    let expected_prompt = cfg
                        .legacy_migration
                        .legacy_system_prompts
                        .get(legacy_id)
                        .map(String::as_str);
                    let is_untouched = expected_prompt
                        .is_some_and(|p| existing.system_prompt.trim() == p);
                    if is_untouched && !self.agent_has_references(&existing.id)? {
                        let _ = self.delete_agent(&existing.id)?;
                    }
                }
            }

            // 2. Upgrade untouched legacy default bots (e.g. `assistant`) to the
            //    configured descriptions, prompts, and structured `delegation_rules`.
            for spec in &cfg.bots {
                if let Some(mut existing) = self.get_agent(&spec.id)? {
                    let expected_legacy = cfg
                        .legacy_migration
                        .legacy_system_prompts
                        .get(&spec.id)
                        .map(String::as_str);
                    if expected_legacy.is_some_and(|p| existing.system_prompt.trim() == p) {
                        existing.description = spec.description.clone();
                        existing.system_prompt = spec.system_prompt.clone();
                        if existing.delegation_rules.is_empty() && !spec.delegation_rules.is_empty()
                        {
                            existing.delegation_rules = spec.delegation_rules.clone();
                        }
                        self.upsert_agent(&existing)?;
                    }
                } else {
                    self.upsert_agent(&LogicalAgent {
                        id: spec.id.clone(),
                        name: spec.id.clone(),
                        title: spec.title.clone(),
                        description: spec.description.clone(),
                        system_prompt: spec.system_prompt.clone(),
                        soul: spec.soul.clone(),
                        default_target_id: spec
                            .default_target_id
                            .clone()
                            .or_else(|| Some("local".to_string())),
                        default_executor: None,
                        default_model: None,
                        default_reasoning_effort: None,
                        default_permission_mode: None,
                        default_workspace: None,
                        delegation_rules: spec.delegation_rules.clone(),
                        enabled: true,
                        created_at: now,
                        updated_at: now,
                    })?;
                }
            }

            self.set_runtime_setting("default_bots_v2_migrated", Some("1"))?;
        } else if let Some(primary) = cfg.bots.first()
            && self.get_agent(&primary.id)?.is_none()
        {
            // Always guarantee the primary built-in Bot (first entry in config,
            // e.g. `assistant`) exists while respecting explicit user deletion of
            // secondary default Bots after initial seeding.
            self.upsert_agent(&LogicalAgent {
                id: primary.id.clone(),
                name: primary.id.clone(),
                title: primary.title.clone(),
                description: primary.description.clone(),
                system_prompt: primary.system_prompt.clone(),
                soul: primary.soul.clone(),
                default_target_id: primary
                    .default_target_id
                    .clone()
                    .or_else(|| Some("local".to_string())),
                default_executor: None,
                default_model: None,
                default_reasoning_effort: None,
                default_permission_mode: None,
                default_workspace: None,
                delegation_rules: primary.delegation_rules.clone(),
                enabled: true,
                created_at: now,
                updated_at: now,
            })?;
        }
        Ok(())
    }

    /// Returns `true` if any session, channel, cron job, or memory references `agent_id`.
    fn agent_has_references(&self, agent_id: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        for sql in [
            "SELECT EXISTS(SELECT 1 FROM sessions WHERE agent_id = ?1 LIMIT 1)",
            "SELECT EXISTS(SELECT 1 FROM channels WHERE agent_id = ?1 LIMIT 1)",
            "SELECT EXISTS(SELECT 1 FROM cron_jobs WHERE agent_id = ?1 LIMIT 1)",
            "SELECT EXISTS(SELECT 1 FROM memories WHERE agent_id = ?1 LIMIT 1)",
        ] {
            let exists: i64 = conn.query_row(sql, params![agent_id], |r| r.get(0))?;
            if exists != 0 {
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// Applies config-driven, role-differentiated model assignments to Bots in `plan`.
    ///
    /// When `force` is `false`, this runs at most once per installation (tracked
    /// via `runtime_settings["default_bot_models_assigned_v1"]`) and only fills
    /// Bots that do not already carry an explicit `default_executor` or
    /// `default_model`. When `force` is `true`, updates every Bot present in `plan`.
    pub fn apply_default_bot_model_plan(
        &self,
        plan: &crate::bot_defaults::DefaultBotModelPlan,
        force: bool,
    ) -> Result<Vec<String>> {
        if plan.is_empty() {
            return Ok(Vec::new());
        }
        if !force
            && self
                .get_runtime_setting("default_bot_models_assigned_v1")?
                .as_deref()
                == Some("1")
        {
            return Ok(Vec::new());
        }

        let now = Utc::now();
        let mut updated = Vec::new();
        for (bot_id, assign) in &plan.assignments {
            let Some(mut bot) = self.get_agent(bot_id)? else {
                continue;
            };
            let is_unassigned = bot.default_executor.is_none() && bot.default_model.is_none();
            if force || is_unassigned {
                bot.default_executor = Some(assign.executor.clone());
                bot.default_model = assign.model.clone();
                bot.default_reasoning_effort = assign.reasoning_effort.clone();
                bot.updated_at = now;
                self.upsert_agent(&bot)?;
                updated.push(bot.id);
            }
        }

        self.set_runtime_setting("default_bot_models_assigned_v1", Some("1"))?;
        Ok(updated)
    }

    // -------------------------------------------------------------------------
    // Targets
    // -------------------------------------------------------------------------

    pub fn upsert_target(&self, target: &Target) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO targets (
                id, name, kind, host, user, port, identity_file, auth_socket,
                inject_mode, auto_connect, remote_socket_path, status, last_error,
                capabilities_json, created_at, updated_at
             ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16)
             ON CONFLICT(id) DO UPDATE SET
                name=excluded.name,
                kind=excluded.kind,
                host=excluded.host,
                user=excluded.user,
                port=excluded.port,
                identity_file=excluded.identity_file,
                auth_socket=excluded.auth_socket,
                inject_mode=excluded.inject_mode,
                auto_connect=excluded.auto_connect,
                remote_socket_path=excluded.remote_socket_path,
                status=excluded.status,
                last_error=excluded.last_error,
                capabilities_json=excluded.capabilities_json,
                updated_at=excluded.updated_at",
            params![
                target.id,
                target.name,
                serde_enum(&target.kind),
                target.host,
                target.user,
                target.port.map(i64::from),
                target.identity_file,
                target.auth_socket,
                serde_enum(&target.inject_mode),
                if target.auto_connect { 1 } else { 0 },
                target.remote_socket_path,
                serde_enum(&target.status),
                target.last_error,
                serde_json::to_string(&target.capabilities)?,
                target.created_at.to_rfc3339(),
                target.updated_at.to_rfc3339(),
            ],
        )?;
        Ok(())
    }

    pub fn get_target(&self, id_or_name: &str) -> Result<Option<Target>> {
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            "SELECT id, name, kind, host, user, port, identity_file, auth_socket,
                    inject_mode, auto_connect, remote_socket_path, status, last_error,
                    capabilities_json, created_at, updated_at
             FROM targets WHERE id = ?1 OR name = ?1 LIMIT 1",
            params![id_or_name],
            row_to_target,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn list_targets(&self) -> Result<Vec<Target>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, name, kind, host, user, port, identity_file, auth_socket,
                    inject_mode, auto_connect, remote_socket_path, status, last_error,
                    capabilities_json, created_at, updated_at
             FROM targets ORDER BY CASE WHEN id = 'local' THEN 0 ELSE 1 END, name ASC",
        )?;
        let rows = stmt.query_map([], row_to_target)?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn update_target_status(
        &self,
        id: &str,
        status: TargetStatus,
        last_error: Option<&str>,
        remote_socket_path: Option<&str>,
    ) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        let now = Utc::now().to_rfc3339();
        conn.execute(
            "UPDATE targets SET status = ?1, last_error = ?2,
             remote_socket_path = COALESCE(?3, remote_socket_path), updated_at = ?4
             WHERE id = ?5",
            params![serde_enum(&status), last_error, remote_socket_path, now, id],
        )?;
        Ok(())
    }

    pub fn update_target_capabilities(&self, id: &str, caps: &TargetCapabilities) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        let now = Utc::now().to_rfc3339();
        conn.execute(
            "UPDATE targets SET capabilities_json = ?1, updated_at = ?2 WHERE id = ?3",
            params![serde_json::to_string(caps)?, now, id],
        )?;
        Ok(())
    }

    pub fn delete_target(&self, id_or_name: &str) -> Result<bool> {
        if id_or_name == "local" {
            bail!("cannot delete built-in local target");
        }
        let conn = self.conn.lock().unwrap();
        let count = conn.execute(
            "DELETE FROM targets WHERE id = ?1 OR name = ?1",
            params![id_or_name],
        )?;
        Ok(count > 0)
    }

    // -------------------------------------------------------------------------
    // Channels
    // -------------------------------------------------------------------------

    pub fn upsert_channel(&self, channel: &Channel) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO channels (
                id, name, kind, enabled, config_json, agent_id, default_target_id,
                default_executor, status, created_at, updated_at
             ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)
             ON CONFLICT(id) DO UPDATE SET
                name=excluded.name,
                kind=excluded.kind,
                enabled=excluded.enabled,
                config_json=excluded.config_json,
                agent_id=excluded.agent_id,
                default_target_id=excluded.default_target_id,
                default_executor=excluded.default_executor,
                status=excluded.status,
                updated_at=excluded.updated_at",
            params![
                channel.id,
                channel.name,
                serde_enum(&channel.kind),
                if channel.enabled { 1 } else { 0 },
                serde_json::to_string(&channel.config)?,
                channel.agent_id,
                channel.default_target_id,
                channel.default_executor,
                channel.status,
                channel.created_at.to_rfc3339(),
                channel.updated_at.to_rfc3339(),
            ],
        )?;
        Ok(())
    }

    pub fn list_channels(&self) -> Result<Vec<Channel>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, name, kind, enabled, config_json, agent_id, default_target_id,
                    default_executor, status, created_at, updated_at
             FROM channels ORDER BY created_at ASC",
        )?;
        let rows = stmt.query_map([], row_to_channel)?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn get_channel(&self, id_or_name: &str) -> Result<Option<Channel>> {
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            "SELECT id, name, kind, enabled, config_json, agent_id, default_target_id,
                    default_executor, status, created_at, updated_at
             FROM channels WHERE id = ?1 OR name = ?1 LIMIT 1",
            params![id_or_name],
            row_to_channel,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn update_channel_config_and_status(
        &self,
        id: &str,
        config: &serde_json::Value,
        status: &str,
    ) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE channels SET config_json = ?1, status = ?2, updated_at = ?3 WHERE id = ?4",
            params![serde_json::to_string(config)?, status, Utc::now().to_rfc3339(), id],
        )?;
        Ok(())
    }

    pub fn delete_channel(&self, id_or_name: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let count = conn.execute(
            "DELETE FROM channels WHERE id = ?1 OR name = ?1",
            params![id_or_name],
        )?;
        Ok(count > 0)
    }

    // -------------------------------------------------------------------------
    // Sessions & Automatic Route Isolation
    // -------------------------------------------------------------------------

    /// Resolve an existing session by primary `session_key` or any of `route_aliases`,
    /// or atomically create a brand new isolated session if none matches.
    #[allow(clippy::too_many_arguments)]
    pub fn resolve_or_create_session(
        &self,
        session_key: &str,
        route_aliases: &[String],
        channel_id: Option<&str>,
        channel_kind: ChannelKind,
        reply_target: &serde_json::Value,
        title: Option<&str>,
        default_target_id: Option<&str>,
        default_workspace: Option<&str>,
        default_executor: Option<&str>,
    ) -> Result<(Session, bool)> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;

        // 1. Check direct session_key or alias match (including primary session_key as an alias).
        let mut found_id: Option<String> = tx
            .query_row(
                "SELECT id FROM sessions WHERE session_key = ?1",
                params![session_key],
                |r| r.get(0),
            )
            .optional()?;

        if found_id.is_none() {
            for candidate in std::iter::once(session_key).chain(route_aliases.iter().map(String::as_str)) {
                if let Some(sid) = tx
                    .query_row(
                        "SELECT session_id FROM session_route_aliases WHERE route_key = ?1",
                        params![candidate],
                        |r| r.get::<_, String>(0),
                    )
                    .optional()?
                {
                    found_id = Some(sid);
                    break;
                }
            }
        }

        let now = Utc::now();
        let now_str = now.to_rfc3339();

        let (session, created) = if let Some(sid) = found_id {
            // Update reply_target & register any newly seen route aliases.
            tx.execute(
                "UPDATE sessions SET reply_target_json = ?1, updated_at = ?2 WHERE id = ?3",
                params![serde_json::to_string(reply_target)?, now_str, sid],
            )?;
            for alias in route_aliases {
                tx.execute(
                    "INSERT OR IGNORE INTO session_route_aliases (route_key, session_id, created_at)
                     VALUES (?1, ?2, ?3)",
                    params![alias, sid, now_str],
                )?;
            }
            let session = tx.query_row(
                "SELECT id, session_key, channel_id, channel_kind, agent_id, reply_target_json, title,
                        runtime_home_digest, default_target_id, default_workspace,
                        default_executor, coordinator_cli_session_id, active_project_id, state, created_at, updated_at
                 FROM sessions WHERE id = ?1",
                params![sid],
                row_to_session,
            )?;
            (session, false)
        } else {
            let sid = Uuid::new_v4().to_string();
            let digest = session_home_digest(session_key);
            let title_str = title.unwrap_or("").trim().to_string();
            tx.execute(
                "INSERT INTO sessions (
                    id, session_key, channel_id, channel_kind, agent_id, reply_target_json, title,
                    runtime_home_digest, default_target_id, default_workspace, default_executor,
                    coordinator_cli_session_id, active_project_id, state, created_at, updated_at
                 ) VALUES (?1,?2,?3,?4,NULL,?5,?6,?7,?8,?9,?10,NULL,NULL,'active',?11,?12)",
                params![
                    sid,
                    session_key,
                    channel_id,
                    serde_enum(&channel_kind),
                    serde_json::to_string(reply_target)?,
                    title_str,
                    digest,
                    default_target_id,
                    default_workspace,
                    default_executor,
                    now_str,
                    now_str,
                ],
            )?;
            tx.execute(
                "INSERT OR IGNORE INTO session_route_aliases (route_key, session_id, created_at)
                 VALUES (?1, ?2, ?3)",
                params![session_key, sid, now_str],
            )?;
            for alias in route_aliases {
                tx.execute(
                    "INSERT OR IGNORE INTO session_route_aliases (route_key, session_id, created_at)
                     VALUES (?1, ?2, ?3)",
                    params![alias, sid, now_str],
                )?;
            }
            let session = Session {
                id: sid,
                session_key: session_key.to_string(),
                channel_id: channel_id.map(ToString::to_string),
                channel_kind,
                agent_id: None,
                reply_target: reply_target.clone(),
                title: title_str,
                runtime_home_digest: digest,
                default_target_id: default_target_id.map(ToString::to_string),
                default_workspace: default_workspace.map(ToString::to_string),
                default_executor: default_executor.map(ToString::to_string),
                coordinator_cli_session_id: None,
                active_project_id: None,
                state: "active".to_string(),
                created_at: now,
                updated_at: now,
            };
            (session, true)
        };

        tx.commit()?;
        Ok((session, created))
    }

    pub fn get_session(&self, id_or_key: &str) -> Result<Option<Session>> {
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            "SELECT id, session_key, channel_id, channel_kind, agent_id, reply_target_json, title,
                    runtime_home_digest, default_target_id, default_workspace,
                    default_executor, coordinator_cli_session_id, active_project_id, state, created_at, updated_at
             FROM sessions WHERE id = ?1 OR session_key = ?1 LIMIT 1",
            params![id_or_key],
            row_to_session,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn set_session_agent(&self, session_id: &str, agent_id: Option<&str>) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE sessions SET agent_id = ?1, updated_at = ?2 WHERE id = ?3",
            params![agent_id, Utc::now().to_rfc3339(), session_id],
        )?;
        Ok(())
    }

    /// Atomically allocates and returns the next 1-based monotonic session
    /// sequence number for `agent_id` (used for `Session<N>-yymmdd-hh_mm_ss`).
    pub fn next_bot_session_seq(&self, agent_id: &str) -> Result<u64> {
        let key = {
            let trimmed = agent_id.trim();
            if trimmed.is_empty() {
                "assistant"
            } else {
                trimmed
            }
        };
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;
        let current: Option<i64> = tx
            .query_row(
                "SELECT next_seq FROM bot_session_counters WHERE agent_id = ?1",
                params![key],
                |r| r.get(0),
            )
            .optional()?;
        let seq = match current {
            Some(n) if n >= 1 => {
                tx.execute(
                    "UPDATE bot_session_counters SET next_seq = ?1 WHERE agent_id = ?2",
                    params![n + 1, key],
                )?;
                n as u64
            }
            _ => {
                tx.execute(
                    "INSERT OR REPLACE INTO bot_session_counters (agent_id, next_seq) VALUES (?1, 2)",
                    params![key],
                )?;
                1u64
            }
        };
        tx.commit()?;
        Ok(seq)
    }

    pub fn update_session_workspace(&self, session_id: &str, workspace: &str) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE sessions SET default_workspace = ?1, updated_at = ?2 WHERE id = ?3",
            params![workspace, Utc::now().to_rfc3339(), session_id],
        )?;
        Ok(())
    }

    /// Ensures a session has an isolated workspace directory when neither the
    /// caller nor the owning Bot explicitly bound a project repository.
    ///
    /// Allocates `<effective_bot_root>/<BotName>/Session<N>-yymmdd-hh_mm_ss[_<offset>]/`,
    /// persists it into `sessions.default_workspace`, and returns the resolved path.
    pub fn ensure_session_workspace(
        &self,
        config: &crate::config::EngineConfig,
        session: &mut Session,
        explicit_workspace: Option<&str>,
        agent_id_override: Option<&str>,
    ) -> Result<String> {
        if let Some(ws) = explicit_workspace.map(str::trim).filter(|s| !s.is_empty()) {
            return Ok(ws.to_string());
        }
        if let Some(existing) = session
            .default_workspace
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return Ok(existing.to_string());
        }

        let effective_agent_id = agent_id_override
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                session
                    .agent_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or("assistant");

        let logical_agent = self.get_agent(effective_agent_id)?;
        if let Some(bot_ws) = logical_agent
            .as_ref()
            .and_then(|a| a.default_workspace.as_deref())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            self.update_session_workspace(&session.id, bot_ws)?;
            session.default_workspace = Some(bot_ws.to_string());
            return Ok(bot_ws.to_string());
        }

        let runtime_defaults = self.load_runtime_defaults().unwrap_or_default();
        let bot_root = runtime_defaults
            .default_workspace
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| config.bot_root_dir());

        let bot_display_name = logical_agent
            .as_ref()
            .map(|a| a.title.as_str())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(effective_agent_id);

        let seq = self.next_bot_session_seq(effective_agent_id)?;
        let ws_path = crate::isolation::allocate_bot_session_workspace(
            &bot_root,
            bot_display_name,
            seq,
            chrono::Local::now(),
        )?;
        let ws_str = ws_path.to_string_lossy().to_string();
        self.update_session_workspace(&session.id, &ws_str)?;
        session.default_workspace = Some(ws_str.clone());
        Ok(ws_str)
    }

    /// Returns all underlying CLI session IDs owned by AdeckDaemon Bot sessions
    /// (`sessions.coordinator_cli_session_id`) and Bot worker dispatches
    /// (`dispatches.cli_session_id`) so historical CLI Agent listings can
    /// exclude Bot execution runs even when a Bot operated inside a user repo.
    pub fn list_bot_execution_cli_session_ids(&self) -> Result<std::collections::HashSet<String>> {
        let conn = self.conn.lock().unwrap();
        let mut ids = std::collections::HashSet::new();
        for sql in [
            "SELECT coordinator_cli_session_id FROM sessions WHERE coordinator_cli_session_id IS NOT NULL AND trim(coordinator_cli_session_id) != ''",
            "SELECT cli_session_id FROM dispatches WHERE cli_session_id IS NOT NULL AND trim(cli_session_id) != ''",
        ] {
            let mut stmt = conn.prepare(sql)?;
            let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
            for row in rows {
                let id = row?.trim().to_string();
                if !id.is_empty() {
                    ids.insert(id);
                }
            }
        }
        Ok(ids)
    }

    pub fn update_session_coordinator_cli_session_id(
        &self,
        session_id: &str,
        cli_session_id: Option<&str>,
    ) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE sessions SET coordinator_cli_session_id = ?1, updated_at = ?2 WHERE id = ?3",
            params![cli_session_id, Utc::now().to_rfc3339(), session_id],
        )?;
        Ok(())
    }

    pub fn update_session_title(&self, session_id: &str, title: &str) -> Result<Option<Session>> {
        let conn = self.conn.lock().unwrap();
        let trimmed = title.trim();
        let updated = conn.execute(
            "UPDATE sessions SET title = ?1, updated_at = ?2 WHERE id = ?3 OR session_key = ?3",
            params![trimmed, Utc::now().to_rfc3339(), session_id],
        )?;
        if updated == 0 {
            return Ok(None);
        }
        conn.query_row(
            "SELECT id, session_key, channel_id, channel_kind, agent_id, reply_target_json, title,
                    runtime_home_digest, default_target_id, default_workspace,
                    default_executor, coordinator_cli_session_id, active_project_id, state, created_at, updated_at
             FROM sessions WHERE id = ?1 OR session_key = ?1 LIMIT 1",
            params![session_id],
            row_to_session,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn update_session_pinned(
        &self,
        session_id: &str,
        pinned: bool,
    ) -> Result<Option<Session>> {
        let conn = self.conn.lock().unwrap();
        let existing: Option<(String, String)> = conn
            .query_row(
                "SELECT id, reply_target_json FROM sessions WHERE id = ?1 OR session_key = ?1 LIMIT 1",
                params![session_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let Some((sid, reply_target_raw)) = existing else {
            return Ok(None);
        };
        let mut target: serde_json::Value =
            serde_json::from_str(&reply_target_raw).unwrap_or_else(|_| serde_json::json!({}));
        if !target.is_object() {
            target = serde_json::json!({});
        }
        let now_str = Utc::now().to_rfc3339();
        if let Some(obj) = target.as_object_mut() {
            obj.insert("pinned".to_string(), serde_json::Value::Bool(pinned));
            if pinned {
                obj.insert(
                    "pinned_at".to_string(),
                    serde_json::Value::String(now_str.clone()),
                );
            } else {
                obj.remove("pinned_at");
            }
        }
        conn.execute(
            "UPDATE sessions SET reply_target_json = ?1, updated_at = ?2 WHERE id = ?3",
            params![serde_json::to_string(&target)?, now_str, sid],
        )?;
        conn.query_row(
            "SELECT id, session_key, channel_id, channel_kind, agent_id, reply_target_json, title,
                    runtime_home_digest, default_target_id, default_workspace,
                    default_executor, coordinator_cli_session_id, active_project_id, state, created_at, updated_at
             FROM sessions WHERE id = ?1 LIMIT 1",
            params![sid],
            row_to_session,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn delete_session(&self, id_or_key: &str) -> Result<bool> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;
        let sid: Option<String> = tx
            .query_row(
                "SELECT id FROM sessions WHERE id = ?1 OR session_key = ?1 LIMIT 1",
                params![id_or_key],
                |r| r.get(0),
            )
            .optional()?;
        let Some(sid) = sid else {
            return Ok(false);
        };
        tx.execute("DELETE FROM session_route_aliases WHERE session_id = ?1", params![sid])?;
        tx.execute("DELETE FROM messages WHERE session_id = ?1", params![sid])?;
        tx.execute("DELETE FROM attentions WHERE session_id = ?1", params![sid])?;
        tx.execute("DELETE FROM dispatches WHERE session_id = ?1", params![sid])?;
        let deleted = tx.execute("DELETE FROM sessions WHERE id = ?1", params![sid])?;
        tx.commit()?;
        Ok(deleted > 0)
    }

    pub fn list_sessions(&self, channel_id: Option<&str>, limit: usize) -> Result<Vec<Session>> {
        let conn = self.conn.lock().unwrap();
        let limit = limit.clamp(1, 200) as i64;
        let mut out = Vec::new();
        if let Some(cid) = channel_id {
            let mut stmt = conn.prepare(
                "SELECT id, session_key, channel_id, channel_kind, agent_id, reply_target_json, title,
                        runtime_home_digest, default_target_id, default_workspace,
                        default_executor, coordinator_cli_session_id, active_project_id, state, created_at, updated_at
                 FROM sessions WHERE channel_id = ?1 ORDER BY updated_at DESC LIMIT ?2",
            )?;
            for r in stmt.query_map(params![cid, limit], row_to_session)? {
                out.push(r?);
            }
        } else {
            let mut stmt = conn.prepare(
                "SELECT id, session_key, channel_id, channel_kind, agent_id, reply_target_json, title,
                        runtime_home_digest, default_target_id, default_workspace,
                        default_executor, coordinator_cli_session_id, active_project_id, state, created_at, updated_at
                 FROM sessions ORDER BY updated_at DESC LIMIT ?1",
            )?;
            for r in stmt.query_map(params![limit], row_to_session)? {
                out.push(r?);
            }
        }
        Ok(out)
    }

    pub fn append_message(
        &self,
        session_id: &str,
        turn_id: Option<&str>,
        role: &str,
        content: &str,
        metadata: &serde_json::Value,
    ) -> Result<Message> {
        let conn = self.conn.lock().unwrap();
        let now = Utc::now();
        let msg = Message {
            id: Uuid::new_v4().to_string(),
            session_id: session_id.to_string(),
            turn_id: turn_id.map(ToString::to_string),
            role: role.to_string(),
            content: content.to_string(),
            metadata: metadata.clone(),
            created_at: now,
        };
        conn.execute(
            "INSERT INTO messages (id, session_id, turn_id, role, content, metadata_json, created_at)
             VALUES (?1,?2,?3,?4,?5,?6,?7)",
            params![
                msg.id,
                msg.session_id,
                msg.turn_id,
                msg.role,
                msg.content,
                serde_json::to_string(&msg.metadata)?,
                msg.created_at.to_rfc3339(),
            ],
        )?;
        conn.execute(
            "UPDATE sessions SET updated_at = ?1,
             title = CASE WHEN title = '' AND ?2 = 'user' THEN substr(?3, 1, 72) ELSE title END
             WHERE id = ?4",
            params![now.to_rfc3339(), role, content.trim(), session_id],
        )?;
        Ok(msg)
    }

    pub fn list_messages(&self, session_id: &str, limit: usize) -> Result<Vec<Message>> {
        let conn = self.conn.lock().unwrap();
        let limit = limit.clamp(1, 2000) as i64;
        // Fetch the newest `limit` messages and reverse into chronological order
        // so long sessions always show the latest turns instead of truncating at the start.
        let mut stmt = conn.prepare(
            "SELECT id, session_id, turn_id, role, content, metadata_json, created_at
             FROM messages WHERE session_id = ?1 ORDER BY created_at DESC, rowid DESC LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![session_id, limit], |r| {
            let meta_raw: String = r.get(5)?;
            let created_raw: String = r.get(6)?;
            Ok(Message {
                id: r.get(0)?,
                session_id: r.get(1)?,
                turn_id: r.get(2)?,
                role: r.get(3)?,
                content: r.get(4)?,
                metadata: serde_json::from_str(&meta_raw).unwrap_or(serde_json::json!({})),
                created_at: parse_dt(&created_raw),
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        out.reverse();
        Ok(out)
    }

    // -------------------------------------------------------------------------
    // Dispatches & Lease Enforcement
    // -------------------------------------------------------------------------

    pub fn insert_dispatch(&self, dispatch: &Dispatch, lease_hash: &str) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO dispatches (
                id, session_id, project_id, ticket_id, target_id, executor, model,
                surface, workspace_path, worktree_path, runtime_home_path, tmux_session,
                cli_session_id, pid, prompt, attempt, lease_hash, state, current_tool,
                progress_note, stop_reason, exit_code, summary, diff_stat,
                modified_files_json, tail_output, last_heartbeat_at, created_at, updated_at
             ) VALUES (
                ?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,
                ?19,?20,?21,?22,?23,?24,?25,?26,?27,?28,?29
             )",
            params![
                dispatch.id,
                dispatch.session_id,
                dispatch.project_id,
                dispatch.ticket_id,
                dispatch.target_id,
                dispatch.executor,
                dispatch.model,
                serde_enum(&dispatch.surface),
                dispatch.workspace_path,
                dispatch.worktree_path,
                dispatch.runtime_home_path,
                dispatch.tmux_session,
                dispatch.cli_session_id,
                dispatch.pid.map(i64::from),
                dispatch.prompt,
                i64::from(dispatch.attempt),
                lease_hash,
                dispatch.state.as_str(),
                dispatch.current_tool,
                dispatch.progress_note,
                dispatch.stop_reason,
                dispatch.exit_code,
                dispatch.summary,
                dispatch.diff_stat,
                serde_json::to_string(&dispatch.modified_files)?,
                dispatch.tail_output,
                dispatch.last_heartbeat_at.to_rfc3339(),
                dispatch.created_at.to_rfc3339(),
                dispatch.updated_at.to_rfc3339(),
            ],
        )?;
        Ok(())
    }

    pub fn verify_dispatch_lease(&self, dispatch_id: &str, bearer_token: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let expected: Option<(String, String)> = conn
            .query_row(
                "SELECT lease_hash, state FROM dispatches WHERE id = ?1",
                params![dispatch_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let Some((stored_hash, state_raw)) = expected else {
            return Ok(false);
        };
        let state = parse_dispatch_state(&state_raw);
        if state.is_terminal() {
            return Ok(false);
        }
        Ok(stored_hash == hash_lease_token(bearer_token))
    }

    pub fn get_dispatch(&self, dispatch_id: &str) -> Result<Option<Dispatch>> {
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            "SELECT id, session_id, project_id, ticket_id, target_id, executor, model,
                    surface, workspace_path, worktree_path, runtime_home_path, tmux_session,
                    cli_session_id, pid, prompt, attempt, state, current_tool, progress_note,
                    stop_reason, exit_code, summary, diff_stat, modified_files_json,
                    tail_output, last_heartbeat_at, created_at, updated_at
             FROM dispatches WHERE id = ?1",
            params![dispatch_id],
            row_to_dispatch,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn list_dispatches(
        &self,
        session_id: Option<&str>,
        active_only: bool,
        limit: usize,
    ) -> Result<Vec<Dispatch>> {
        let conn = self.conn.lock().unwrap();
        let limit = limit.clamp(1, 200) as i64;
        let mut sql = String::from(
            "SELECT id, session_id, project_id, ticket_id, target_id, executor, model,
                    surface, workspace_path, worktree_path, runtime_home_path, tmux_session,
                    cli_session_id, pid, prompt, attempt, state, current_tool, progress_note,
                    stop_reason, exit_code, summary, diff_stat, modified_files_json,
                    tail_output, last_heartbeat_at, created_at, updated_at
             FROM dispatches WHERE 1=1",
        );
        if session_id.is_some() {
            sql.push_str(" AND session_id = ?1");
        }
        if active_only {
            sql.push_str(" AND state NOT IN ('completed','failed','exited_unexpectedly','canceled')");
        }
        sql.push_str(" ORDER BY updated_at DESC LIMIT ");
        sql.push_str(&limit.to_string());

        let mut stmt = conn.prepare(&sql)?;
        let mut out = Vec::new();
        if let Some(sid) = session_id {
            for r in stmt.query_map(params![sid], row_to_dispatch)? {
                out.push(r?);
            }
        } else {
            for r in stmt.query_map([], row_to_dispatch)? {
                out.push(r?);
            }
        }
        Ok(out)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_dispatch_progress(
        &self,
        dispatch_id: &str,
        state: Option<DispatchState>,
        pid: Option<u32>,
        cli_session_id: Option<&str>,
        current_tool: Option<Option<&str>>,
        progress_note: Option<&str>,
        tail_output: Option<&str>,
    ) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        let now = Utc::now().to_rfc3339();
        if let Some(st) = state {
            conn.execute(
                "UPDATE dispatches SET state = ?1, last_heartbeat_at = ?2, updated_at = ?2 WHERE id = ?3",
                params![st.as_str(), now, dispatch_id],
            )?;
        } else {
            conn.execute(
                "UPDATE dispatches SET last_heartbeat_at = ?1, updated_at = ?1 WHERE id = ?2",
                params![now, dispatch_id],
            )?;
        }
        if let Some(p) = pid {
            conn.execute(
                "UPDATE dispatches SET pid = ?1 WHERE id = ?2",
                params![i64::from(p), dispatch_id],
            )?;
        }
        if let Some(csid) = cli_session_id {
            conn.execute(
                "UPDATE dispatches SET cli_session_id = ?1 WHERE id = ?2",
                params![csid, dispatch_id],
            )?;
        }
        if let Some(tool_opt) = current_tool {
            conn.execute(
                "UPDATE dispatches SET current_tool = ?1 WHERE id = ?2",
                params![tool_opt, dispatch_id],
            )?;
        }
        if let Some(note) = progress_note {
            conn.execute(
                "UPDATE dispatches SET progress_note = ?1 WHERE id = ?2",
                params![note, dispatch_id],
            )?;
        }
        if let Some(tail) = tail_output {
            conn.execute(
                "UPDATE dispatches SET tail_output = ?1 WHERE id = ?2",
                params![tail, dispatch_id],
            )?;
        }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn finalize_dispatch(
        &self,
        dispatch_id: &str,
        state: DispatchState,
        stop_reason: Option<&str>,
        exit_code: Option<i32>,
        summary: Option<&str>,
        diff_stat: Option<&str>,
        modified_files: Option<&[String]>,
        tail_output: Option<&str>,
    ) -> Result<Option<Dispatch>> {
        let conn = self.conn.lock().unwrap();
        let now = Utc::now().to_rfc3339();
        let files_json = modified_files
            .map(|f| serde_json::to_string(f).unwrap_or_else(|_| "[]".to_string()));
        conn.execute(
            "UPDATE dispatches SET
                state = ?1,
                stop_reason = COALESCE(?2, stop_reason),
                exit_code = COALESCE(?3, exit_code),
                summary = COALESCE(?4, summary),
                diff_stat = COALESCE(?5, diff_stat),
                modified_files_json = COALESCE(?6, modified_files_json),
                tail_output = COALESCE(?7, tail_output),
                current_tool = NULL,
                last_heartbeat_at = ?8,
                updated_at = ?8
             WHERE id = ?9",
            params![
                state.as_str(),
                stop_reason,
                exit_code,
                summary,
                diff_stat,
                files_json,
                tail_output,
                now,
                dispatch_id,
            ],
        )?;
        conn.query_row(
            "SELECT id, session_id, project_id, ticket_id, target_id, executor, model,
                    surface, workspace_path, worktree_path, runtime_home_path, tmux_session,
                    cli_session_id, pid, prompt, attempt, state, current_tool, progress_note,
                    stop_reason, exit_code, summary, diff_stat, modified_files_json,
                    tail_output, last_heartbeat_at, created_at, updated_at
             FROM dispatches WHERE id = ?1",
            params![dispatch_id],
            row_to_dispatch,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn active_runtime_home_digests(&self) -> Result<Vec<String>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT DISTINCT s.runtime_home_digest
             FROM sessions s
             JOIN dispatches d ON d.session_id = s.id
             WHERE d.state NOT IN ('completed','failed','exited_unexpectedly','canceled')",
        )?;
        let mut out = Vec::new();
        for r in stmt.query_map([], |row| row.get::<_, String>(0))? {
            out.push(r?);
        }
        Ok(out)
    }

    // -------------------------------------------------------------------------
    // Projects & DAG Orchestration
    // -------------------------------------------------------------------------

    #[allow(clippy::too_many_arguments)]
    pub fn create_project_dag(
        &self,
        session_id: &str,
        title: &str,
        objective: &str,
        workspace_path: &str,
        specs: &[TicketSpec],
    ) -> Result<ProjectSnapshot> {
        if specs.is_empty() {
            bail!("orchestration requires at least one ticket");
        }
        validate_dag_acyclic(specs)?;

        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;
        let now = Utc::now();
        let now_str = now.to_rfc3339();
        let project_id = Uuid::new_v4().to_string();

        tx.execute(
            "INSERT INTO projects (id, session_id, title, objective, workspace_path, state, created_at, updated_at)
             VALUES (?1,?2,?3,?4,?5,'running',?6,?7)",
            params![project_id, session_id, title, objective, workspace_path, now_str, now_str],
        )?;
        tx.execute(
            "UPDATE sessions SET active_project_id = ?1, updated_at = ?2 WHERE id = ?3",
            params![project_id, now_str, session_id],
        )?;

        let mut tickets = Vec::with_capacity(specs.len());
        for (idx, spec) in specs.iter().enumerate() {
            let tid = Uuid::new_v4().to_string();
            let initial_state = if spec.depends_on.is_empty() {
                TicketState::Ready
            } else {
                TicketState::Planned
            };
            tx.execute(
                "INSERT INTO tickets (
                    id, project_id, ticket_key, ordinal, title, prompt, target_id,
                    executor, model, surface, worktree_policy, depends_on_json, state,
                    latest_dispatch_id, summary, created_at, updated_at
                 ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,NULL,NULL,?14,?15)",
                params![
                    tid,
                    project_id,
                    spec.ticket_key,
                    idx as i32,
                    spec.title,
                    spec.prompt,
                    spec.target_id,
                    spec.executor,
                    spec.model,
                    serde_enum(&spec.surface),
                    serde_enum(&spec.worktree_policy),
                    serde_json::to_string(&spec.depends_on)?,
                    serde_enum(&initial_state),
                    now_str,
                    now_str,
                ],
            )?;
            tickets.push(Ticket {
                id: tid,
                project_id: project_id.clone(),
                ticket_key: spec.ticket_key.clone(),
                ordinal: idx as i32,
                title: spec.title.clone(),
                prompt: spec.prompt.clone(),
                target_id: spec.target_id.clone(),
                executor: spec.executor.clone(),
                model: spec.model.clone(),
                surface: spec.surface,
                worktree_policy: spec.worktree_policy,
                depends_on: spec.depends_on.clone(),
                state: initial_state,
                latest_dispatch_id: None,
                summary: None,
                created_at: now,
                updated_at: now,
            });
        }

        tx.commit()?;
        Ok(ProjectSnapshot {
            project: Project {
                id: project_id,
                session_id: session_id.to_string(),
                title: title.to_string(),
                objective: objective.to_string(),
                workspace_path: workspace_path.to_string(),
                state: ProjectState::Running,
                created_at: now,
                updated_at: now,
            },
            tickets,
        })
    }

    pub fn get_project_snapshot(&self, project_id: &str) -> Result<Option<ProjectSnapshot>> {
        let conn = self.conn.lock().unwrap();
        let project = conn
            .query_row(
                "SELECT id, session_id, title, objective, workspace_path, state, created_at, updated_at
                 FROM projects WHERE id = ?1",
                params![project_id],
                row_to_project,
            )
            .optional()?;
        let Some(project) = project else {
            return Ok(None);
        };
        let mut stmt = conn.prepare(
            "SELECT id, project_id, ticket_key, ordinal, title, prompt, target_id,
                    executor, model, surface, worktree_policy, depends_on_json, state,
                    latest_dispatch_id, summary, created_at, updated_at
             FROM tickets WHERE project_id = ?1 ORDER BY ordinal ASC",
        )?;
        let mut tickets = Vec::new();
        for r in stmt.query_map(params![project_id], row_to_ticket)? {
            tickets.push(r?);
        }
        Ok(Some(ProjectSnapshot { project, tickets }))
    }

    pub fn mark_ticket_running(&self, ticket_id: &str, dispatch_id: &str) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE tickets SET state = 'running', latest_dispatch_id = ?1, updated_at = ?2 WHERE id = ?3",
            params![dispatch_id, Utc::now().to_rfc3339(), ticket_id],
        )?;
        Ok(())
    }

    /// Update a ticket's outcome, promote any downstream tickets whose dependencies
    /// are all `succeeded` to `ready`, and recompute the parent project's aggregate state.
    /// Returns the newly ready tickets that can immediately be dispatched.
    pub fn advance_ticket_and_project(
        &self,
        project_id: &str,
        ticket_id: &str,
        new_state: TicketState,
        summary: Option<&str>,
    ) -> Result<(ProjectState, Vec<Ticket>)> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;
        let now_str = Utc::now().to_rfc3339();

        tx.execute(
            "UPDATE tickets SET state = ?1, summary = COALESCE(?2, summary), updated_at = ?3
             WHERE id = ?4",
            params![serde_enum(&new_state), summary, now_str, ticket_id],
        )?;

        let mut tickets = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT id, project_id, ticket_key, ordinal, title, prompt, target_id,
                        executor, model, surface, worktree_policy, depends_on_json, state,
                        latest_dispatch_id, summary, created_at, updated_at
                 FROM tickets WHERE project_id = ?1 ORDER BY ordinal ASC",
            )?;
            for r in stmt.query_map(params![project_id], row_to_ticket)? {
                tickets.push(r?);
            }
        }

        let succeeded_keys: std::collections::HashSet<String> = tickets
            .iter()
            .filter(|t| t.state == TicketState::Succeeded)
            .map(|t| t.ticket_key.clone())
            .collect();

        let mut newly_ready = Vec::new();
        for t in &mut tickets {
            if t.state == TicketState::Planned
                && t.depends_on
                    .iter()
                    .all(|dep| succeeded_keys.contains(dep.as_str()))
            {
                tx.execute(
                    "UPDATE tickets SET state = 'ready', updated_at = ?1 WHERE id = ?2",
                    params![now_str, t.id],
                )?;
                t.state = TicketState::Ready;
                newly_ready.push(t.clone());
            }
        }

        let project_state = if tickets.iter().all(|t| t.state == TicketState::Succeeded) {
            ProjectState::Succeeded
        } else if tickets.iter().any(|t| t.state == TicketState::Running || t.state == TicketState::Ready) {
            ProjectState::Running
        } else if tickets.iter().any(|t| t.state == TicketState::Failed) {
            ProjectState::Failed
        } else if tickets.iter().any(|t| t.state == TicketState::Blocked) {
            ProjectState::Blocked
        } else if tickets.iter().all(|t| t.state == TicketState::Canceled) {
            ProjectState::Canceled
        } else {
            ProjectState::Running
        };

        tx.execute(
            "UPDATE projects SET state = ?1, updated_at = ?2 WHERE id = ?3",
            params![serde_enum(&project_state), now_str, project_id],
        )?;

        tx.commit()?;
        Ok((project_state, newly_ready))
    }

    // -------------------------------------------------------------------------
    // Attentions (Permission Requests & Worker Ask)
    // -------------------------------------------------------------------------

    #[allow(clippy::too_many_arguments)]
    pub fn create_attention(
        &self,
        session_id: Option<&str>,
        dispatch_id: Option<&str>,
        target_id: &str,
        kind: AttentionKind,
        title: &str,
        detail: &str,
        options: &[String],
        payload: &serde_json::Value,
    ) -> Result<Attention> {
        let conn = self.conn.lock().unwrap();
        let now = Utc::now();
        let att = Attention {
            id: Uuid::new_v4().to_string(),
            session_id: session_id.map(ToString::to_string),
            dispatch_id: dispatch_id.map(ToString::to_string),
            target_id: target_id.to_string(),
            kind,
            title: title.to_string(),
            detail: detail.to_string(),
            options: options.to_vec(),
            payload: payload.clone(),
            state: AttentionState::Open,
            resolution: None,
            created_at: now,
            resolved_at: None,
        };
        conn.execute(
            "INSERT INTO attentions (
                id, session_id, dispatch_id, target_id, kind, title, detail,
                options_json, payload_json, state, resolution_json, created_at, resolved_at
             ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,'open',NULL,?10,NULL)",
            params![
                att.id,
                att.session_id,
                att.dispatch_id,
                att.target_id,
                serde_enum(&att.kind),
                att.title,
                att.detail,
                serde_json::to_string(&att.options)?,
                serde_json::to_string(&att.payload)?,
                att.created_at.to_rfc3339(),
            ],
        )?;
        Ok(att)
    }

    pub fn resolve_attention(
        &self,
        attention_id: &str,
        state: AttentionState,
        resolution: &serde_json::Value,
    ) -> Result<Option<Attention>> {
        let conn = self.conn.lock().unwrap();
        let now_str = Utc::now().to_rfc3339();
        conn.execute(
            "UPDATE attentions SET state = ?1, resolution_json = ?2, resolved_at = ?3
             WHERE id = ?4 AND state = 'open'",
            params![
                serde_enum(&state),
                serde_json::to_string(resolution)?,
                now_str,
                attention_id,
            ],
        )?;
        conn.query_row(
            "SELECT id, session_id, dispatch_id, target_id, kind, title, detail,
                    options_json, payload_json, state, resolution_json, created_at, resolved_at
             FROM attentions WHERE id = ?1",
            params![attention_id],
            row_to_attention,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn list_attentions(&self, open_only: bool) -> Result<Vec<Attention>> {
        let conn = self.conn.lock().unwrap();
        let sql = if open_only {
            "SELECT id, session_id, dispatch_id, target_id, kind, title, detail,
                    options_json, payload_json, state, resolution_json, created_at, resolved_at
             FROM attentions WHERE state = 'open' ORDER BY created_at ASC"
        } else {
            "SELECT id, session_id, dispatch_id, target_id, kind, title, detail,
                    options_json, payload_json, state, resolution_json, created_at, resolved_at
             FROM attentions ORDER BY created_at DESC LIMIT 100"
        };
        let mut stmt = conn.prepare(sql)?;
        let mut out = Vec::new();
        for r in stmt.query_map([], row_to_attention)? {
            out.push(r?);
        }
        Ok(out)
    }

    // -------------------------------------------------------------------------
    // Passive Host Sessions (Host-Wide Monitoring)
    // -------------------------------------------------------------------------

    pub fn upsert_passive_host_session(&self, item: &PassiveHostSession) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO passive_host_sessions (
                cli_session_id, target_id, target_name, source, cwd, status,
                last_event, current_tool, tty, updated_at
             ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)
             ON CONFLICT(target_id, cli_session_id) DO UPDATE SET
                target_name=excluded.target_name,
                source=excluded.source,
                cwd=excluded.cwd,
                status=excluded.status,
                last_event=excluded.last_event,
                current_tool=excluded.current_tool,
                tty=excluded.tty,
                updated_at=excluded.updated_at",
            params![
                item.cli_session_id,
                item.target_id,
                item.target_name,
                item.source,
                item.cwd,
                item.status,
                item.last_event,
                item.current_tool,
                item.tty,
                item.updated_at.to_rfc3339(),
            ],
        )?;
        Ok(())
    }

    pub fn list_passive_host_sessions(&self, target_id: Option<&str>) -> Result<Vec<PassiveHostSession>> {
        let conn = self.conn.lock().unwrap();
        let mut out = Vec::new();
        if let Some(tid) = target_id {
            let mut stmt = conn.prepare(
                "SELECT cli_session_id, target_id, target_name, source, cwd, status,
                        last_event, current_tool, tty, updated_at
                 FROM passive_host_sessions WHERE target_id = ?1 ORDER BY updated_at DESC LIMIT 100",
            )?;
            for r in stmt.query_map(params![tid], row_to_passive_session)? {
                out.push(r?);
            }
        } else {
            let mut stmt = conn.prepare(
                "SELECT cli_session_id, target_id, target_name, source, cwd, status,
                        last_event, current_tool, tty, updated_at
                 FROM passive_host_sessions ORDER BY updated_at DESC LIMIT 100",
            )?;
            for r in stmt.query_map([], row_to_passive_session)? {
                out.push(r?);
            }
        }
        Ok(out)
    }

    // -------------------------------------------------------------------------
    // Logical Agents (Multi-Role Profiles)
    // -------------------------------------------------------------------------

    pub fn upsert_agent(&self, agent: &LogicalAgent) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        let delegation_rules_json = serde_json::to_string(&agent.delegation_rules)?;
        conn.execute(
            "INSERT INTO agents (
                id, name, title, description, system_prompt, soul, default_target_id,
                default_executor, default_model, default_reasoning_effort, default_permission_mode,
                default_workspace, delegation_rules_json, enabled, created_at, updated_at
             ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16)
             ON CONFLICT(id) DO UPDATE SET
                name=excluded.name,
                title=excluded.title,
                description=excluded.description,
                system_prompt=excluded.system_prompt,
                soul=excluded.soul,
                default_target_id=excluded.default_target_id,
                default_executor=excluded.default_executor,
                default_model=excluded.default_model,
                default_reasoning_effort=excluded.default_reasoning_effort,
                default_permission_mode=excluded.default_permission_mode,
                default_workspace=excluded.default_workspace,
                delegation_rules_json=excluded.delegation_rules_json,
                enabled=excluded.enabled,
                updated_at=excluded.updated_at",
            params![
                agent.id,
                agent.name,
                agent.title,
                agent.description,
                agent.system_prompt,
                agent.soul,
                agent.default_target_id,
                agent.default_executor,
                agent.default_model,
                agent.default_reasoning_effort,
                agent.default_permission_mode,
                agent.default_workspace,
                delegation_rules_json,
                if agent.enabled { 1 } else { 0 },
                agent.created_at.to_rfc3339(),
                agent.updated_at.to_rfc3339(),
            ],
        )?;
        Ok(())
    }

    pub fn get_agent(&self, id_or_name: &str) -> Result<Option<LogicalAgent>> {
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            "SELECT id, name, title, description, system_prompt, soul, default_target_id,
                    default_executor, default_model, default_reasoning_effort, default_permission_mode,
                    default_workspace, delegation_rules_json, enabled, created_at, updated_at
             FROM agents WHERE id = ?1 OR lower(name) = lower(?1) LIMIT 1",
            params![id_or_name],
            row_to_agent,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn list_agents(&self) -> Result<Vec<LogicalAgent>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, name, title, description, system_prompt, soul, default_target_id,
                    default_executor, default_model, default_reasoning_effort, default_permission_mode,
                    default_workspace, delegation_rules_json, enabled, created_at, updated_at
             FROM agents ORDER BY CASE WHEN name = 'assistant' THEN 0 ELSE 1 END, name ASC",
        )?;
        let mut out = Vec::new();
        for r in stmt.query_map([], row_to_agent)? {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn delete_agent(&self, id_or_name: &str) -> Result<bool> {
        if id_or_name.eq_ignore_ascii_case("assistant") {
            bail!("cannot delete built-in 'assistant' agent");
        }
        let target_ids: Vec<String> = {
            let conn = self.conn.lock().unwrap();
            let mut stmt = conn.prepare(
                "SELECT id FROM agents WHERE id = ?1 OR lower(name) = lower(?1)",
            )?;
            let mut ids = Vec::new();
            for row in stmt.query_map(params![id_or_name], |r| r.get::<_, String>(0))? {
                ids.push(row?);
            }
            ids
        };
        let conn = self.conn.lock().unwrap();
        let now = Utc::now().to_rfc3339();
        for tid in &target_ids {
            let _ = conn.execute(
                "UPDATE cron_jobs SET agent_id = 'assistant', updated_at = ?1 WHERE agent_id = ?2",
                params![now, tid],
            );
        }
        let count = conn.execute(
            "DELETE FROM agents WHERE id = ?1 OR lower(name) = lower(?1)",
            params![id_or_name],
        )?;
        Ok(count > 0)
    }

    // -------------------------------------------------------------------------
    // Long-Term Memories & Cross-Session Search (SQLite FTS5)
    // -------------------------------------------------------------------------

    pub fn add_memory(
        &self,
        scope: &str,
        agent_id: Option<&str>,
        layer: &str,
        summary: &str,
        content: &str,
    ) -> Result<MemoryRecord> {
        self.add_memory_full(
            scope,
            agent_id,
            layer,
            "active",
            summary,
            content,
            &[],
            None,
            None,
            None,
            false,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn add_memory_full(
        &self,
        scope: &str,
        agent_id: Option<&str>,
        layer: &str,
        status: &str,
        summary: &str,
        content: &str,
        tags: &[String],
        source_agent: Option<&str>,
        source_device: Option<&str>,
        source_session_id: Option<&str>,
        pinned: bool,
    ) -> Result<MemoryRecord> {
        let now = Utc::now();
        let rec = MemoryRecord {
            id: Uuid::new_v4().to_string(),
            scope: if scope == "agent" {
                "agent".to_string()
            } else {
                "global".to_string()
            },
            agent_id: agent_id.map(ToString::to_string),
            layer: layer.trim().to_string(),
            status: match status {
                "proposed" => "proposed".to_string(),
                "archived" => "archived".to_string(),
                _ => "active".to_string(),
            },
            summary: summary.trim().to_string(),
            content: content.trim().to_string(),
            tags: tags.to_vec(),
            source_agent: source_agent.map(ToString::to_string),
            source_device: source_device.map(ToString::to_string),
            source_session_id: source_session_id.map(ToString::to_string),
            trust_score: 1.0,
            pinned,
            created_at: now,
            updated_at: now,
            deleted_at: None,
        };
        self.upsert_memory_record(&rec, false)?;
        Ok(rec)
    }

    pub fn upsert_memory_record(&self, rec: &MemoryRecord, lww: bool) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        if lww {
            let existing_updated: Option<String> = conn
                .query_row(
                    "SELECT updated_at FROM memories WHERE id = ?1",
                    params![rec.id],
                    |r| r.get(0),
                )
                .optional()?;
            if let Some(raw) = existing_updated
                && rec.updated_at < parse_dt(&raw)
            {
                return Ok(false);
            }
        }
        conn.execute(
            "INSERT INTO memories (
                id, scope, agent_id, layer, status, summary, content, tags_json,
                source_agent, source_device, source_session_id, trust_score, pinned,
                created_at, updated_at, deleted_at
             ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16)
             ON CONFLICT(id) DO UPDATE SET
                scope=excluded.scope,
                agent_id=excluded.agent_id,
                layer=excluded.layer,
                status=excluded.status,
                summary=excluded.summary,
                content=excluded.content,
                tags_json=excluded.tags_json,
                source_agent=excluded.source_agent,
                source_device=excluded.source_device,
                source_session_id=excluded.source_session_id,
                trust_score=excluded.trust_score,
                pinned=excluded.pinned,
                updated_at=excluded.updated_at,
                deleted_at=excluded.deleted_at",
            params![
                rec.id,
                rec.scope,
                rec.agent_id,
                rec.layer,
                rec.status,
                rec.summary,
                rec.content,
                serde_json::to_string(&rec.tags)?,
                rec.source_agent,
                rec.source_device,
                rec.source_session_id,
                rec.trust_score,
                if rec.pinned { 1 } else { 0 },
                rec.created_at.to_rfc3339(),
                rec.updated_at.to_rfc3339(),
                rec.deleted_at.map(|d| d.to_rfc3339()),
            ],
        )?;
        Ok(true)
    }

    pub fn approve_memory(&self, id: &str) -> Result<Option<MemoryRecord>> {
        let conn = self.conn.lock().unwrap();
        let now_str = Utc::now().to_rfc3339();
        let changed = conn.execute(
            "UPDATE memories SET status = 'active', updated_at = ?1 WHERE id = ?2 AND deleted_at IS NULL",
            params![now_str, id],
        )?;
        if changed == 0 {
            return Ok(None);
        }
        conn.query_row(
            "SELECT id, scope, agent_id, layer, status, summary, content, tags_json,
                    source_agent, source_device, source_session_id, trust_score, pinned,
                    created_at, updated_at, deleted_at
             FROM memories WHERE id = ?1",
            params![id],
            row_to_memory,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn set_memory_pinned(&self, id: &str, pinned: bool) -> Result<Option<MemoryRecord>> {
        let conn = self.conn.lock().unwrap();
        let now_str = Utc::now().to_rfc3339();
        let changed = conn.execute(
            "UPDATE memories SET pinned = ?1, updated_at = ?2 WHERE id = ?3 AND deleted_at IS NULL",
            params![if pinned { 1 } else { 0 }, now_str, id],
        )?;
        if changed == 0 {
            return Ok(None);
        }
        conn.query_row(
            "SELECT id, scope, agent_id, layer, status, summary, content, tags_json,
                    source_agent, source_device, source_session_id, trust_score, pinned,
                    created_at, updated_at, deleted_at
             FROM memories WHERE id = ?1",
            params![id],
            row_to_memory,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn list_memories(&self, agent_id: Option<&str>, limit: usize) -> Result<Vec<MemoryRecord>> {
        let conn = self.conn.lock().unwrap();
        let limit = limit.clamp(1, 200) as i64;
        let mut out = Vec::new();
        if let Some(aid) = agent_id {
            let mut stmt = conn.prepare(
                "SELECT id, scope, agent_id, layer, status, summary, content, tags_json,
                        source_agent, source_device, source_session_id, trust_score, pinned,
                        created_at, updated_at, deleted_at
                 FROM memories WHERE deleted_at IS NULL AND (scope = 'global' OR agent_id = ?1)
                 ORDER BY pinned DESC, trust_score DESC, updated_at DESC LIMIT ?2",
            )?;
            for r in stmt.query_map(params![aid, limit], row_to_memory)? {
                out.push(r?);
            }
        } else {
            let mut stmt = conn.prepare(
                "SELECT id, scope, agent_id, layer, status, summary, content, tags_json,
                        source_agent, source_device, source_session_id, trust_score, pinned,
                        created_at, updated_at, deleted_at
                 FROM memories WHERE deleted_at IS NULL
                 ORDER BY pinned DESC, updated_at DESC LIMIT ?1",
            )?;
            for r in stmt.query_map(params![limit], row_to_memory)? {
                out.push(r?);
            }
        }
        Ok(out)
    }

    /// Returns strictly active, non-deleted memories suitable for projecting into CLI Agents.
    pub fn list_active_memories_for_projection(
        &self,
        agent_id: Option<&str>,
        limit: usize,
    ) -> Result<Vec<MemoryRecord>> {
        let conn = self.conn.lock().unwrap();
        let limit = limit.clamp(1, 50) as i64;
        let mut out = Vec::new();
        if let Some(aid) = agent_id {
            let mut stmt = conn.prepare(
                "SELECT id, scope, agent_id, layer, status, summary, content, tags_json,
                        source_agent, source_device, source_session_id, trust_score, pinned,
                        created_at, updated_at, deleted_at
                 FROM memories
                 WHERE deleted_at IS NULL AND status = 'active' AND (scope = 'global' OR agent_id = ?1)
                 ORDER BY pinned DESC, trust_score DESC, updated_at DESC LIMIT ?2",
            )?;
            for r in stmt.query_map(params![aid, limit], row_to_memory)? {
                out.push(r?);
            }
        } else {
            let mut stmt = conn.prepare(
                "SELECT id, scope, agent_id, layer, status, summary, content, tags_json,
                        source_agent, source_device, source_session_id, trust_score, pinned,
                        created_at, updated_at, deleted_at
                 FROM memories
                 WHERE deleted_at IS NULL AND status = 'active' AND scope = 'global'
                 ORDER BY pinned DESC, trust_score DESC, updated_at DESC LIMIT ?1",
            )?;
            for r in stmt.query_map(params![limit], row_to_memory)? {
                out.push(r?);
            }
        }
        Ok(out)
    }

    /// Lists all memories including tombstones for bidirectional cloud delta sync.
    pub fn list_all_memories_for_sync(&self, limit: usize) -> Result<Vec<MemoryRecord>> {
        let conn = self.conn.lock().unwrap();
        let limit = limit.clamp(1, 500) as i64;
        let mut stmt = conn.prepare(
            "SELECT id, scope, agent_id, layer, status, summary, content, tags_json,
                    source_agent, source_device, source_session_id, trust_score, pinned,
                    created_at, updated_at, deleted_at
             FROM memories ORDER BY updated_at DESC LIMIT ?1",
        )?;
        let mut out = Vec::new();
        for r in stmt.query_map(params![limit], row_to_memory)? {
            out.push(r?);
        }
        Ok(out)
    }

    /// Search memories using SQLite FTS5 first, falling back to LIKE substring matching
    /// (ensuring CJK queries without whitespace tokenization always match reliably).
    pub fn search_memories(
        &self,
        query: &str,
        agent_id: Option<&str>,
        limit: usize,
    ) -> Result<Vec<MemoryRecord>> {
        let q = query.trim();
        if q.is_empty() {
            return self.list_memories(agent_id, limit);
        }
        let conn = self.conn.lock().unwrap();
        let limit = limit.clamp(1, 100) as i64;
        let fts_query = sanitize_fts_query(q);
        let mut out = Vec::new();

        if !fts_query.is_empty() {
            let sql = if agent_id.is_some() {
                "SELECT m.id, m.scope, m.agent_id, m.layer, m.status, m.summary, m.content, m.tags_json,
                        m.source_agent, m.source_device, m.source_session_id, m.trust_score, m.pinned,
                        m.created_at, m.updated_at, m.deleted_at
                 FROM memories_fts f
                 JOIN memories m ON m.id = f.id
                 WHERE memories_fts MATCH ?1 AND m.deleted_at IS NULL AND (m.scope = 'global' OR m.agent_id = ?2)
                 ORDER BY m.pinned DESC, bm25(memories_fts), m.trust_score DESC
                 LIMIT ?3"
            } else {
                "SELECT m.id, m.scope, m.agent_id, m.layer, m.status, m.summary, m.content, m.tags_json,
                        m.source_agent, m.source_device, m.source_session_id, m.trust_score, m.pinned,
                        m.created_at, m.updated_at, m.deleted_at
                 FROM memories_fts f
                 JOIN memories m ON m.id = f.id
                 WHERE memories_fts MATCH ?1 AND m.deleted_at IS NULL
                 ORDER BY m.pinned DESC, bm25(memories_fts), m.trust_score DESC
                 LIMIT ?2"
            };
            if let Ok(mut stmt) = conn.prepare(sql) {
                let iter_res = if let Some(aid) = agent_id {
                    stmt.query_map(params![fts_query, aid, limit], row_to_memory)
                        .map(|rows| rows.filter_map(|r| r.ok()).collect::<Vec<_>>())
                } else {
                    stmt.query_map(params![fts_query, limit], row_to_memory)
                        .map(|rows| rows.filter_map(|r| r.ok()).collect::<Vec<_>>())
                };
                if let Ok(rows) = iter_res {
                    out = rows;
                }
            }
        }

        if out.is_empty() {
            let pattern = format!("%{q}%");
            if let Some(aid) = agent_id {
                let mut stmt = conn.prepare(
                    "SELECT id, scope, agent_id, layer, status, summary, content, tags_json,
                            source_agent, source_device, source_session_id, trust_score, pinned,
                            created_at, updated_at, deleted_at
                     FROM memories
                     WHERE deleted_at IS NULL
                       AND (summary LIKE ?1 OR content LIKE ?1 OR layer LIKE ?1)
                       AND (scope = 'global' OR agent_id = ?2)
                     ORDER BY pinned DESC, trust_score DESC, updated_at DESC LIMIT ?3",
                )?;
                for r in stmt.query_map(params![pattern, aid, limit], row_to_memory)? {
                    out.push(r?);
                }
            } else {
                let mut stmt = conn.prepare(
                    "SELECT id, scope, agent_id, layer, status, summary, content, tags_json,
                            source_agent, source_device, source_session_id, trust_score, pinned,
                            created_at, updated_at, deleted_at
                     FROM memories
                     WHERE deleted_at IS NULL
                       AND (summary LIKE ?1 OR content LIKE ?1 OR layer LIKE ?1)
                     ORDER BY pinned DESC, trust_score DESC, updated_at DESC LIMIT ?2",
                )?;
                for r in stmt.query_map(params![pattern, limit], row_to_memory)? {
                    out.push(r?);
                }
            }
        }
        Ok(out)
    }

    pub fn delete_memory(&self, id: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let now_str = Utc::now().to_rfc3339();
        // Soft-delete tombstone so bidirectional cloud sync propagates deletions across devices.
        let count = conn.execute(
            "UPDATE memories SET deleted_at = ?1, updated_at = ?1 WHERE id = ?2 AND deleted_at IS NULL",
            params![now_str, id],
        )?;
        Ok(count > 0)
    }

    // -------------------------------------------------------------------------
    // Portable Vault Config Assets (Rules, Skills, MCP, Preferences)
    // -------------------------------------------------------------------------

    pub fn upsert_vault_config(&self, item: &VaultConfigItem, lww: bool) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        if lww {
            let existing_updated: Option<String> = conn
                .query_row(
                    "SELECT updated_at FROM vault_configs WHERE id = ?1 OR (kind = ?2 AND slug = ?3) LIMIT 1",
                    params![item.id, item.kind, item.slug],
                    |r| r.get(0),
                )
                .optional()?;
            if let Some(raw) = existing_updated
                && item.updated_at < parse_dt(&raw)
            {
                return Ok(false);
            }
        }
        conn.execute(
            "INSERT INTO vault_configs (
                id, kind, slug, title, description, payload_json, secret_redacted,
                enabled, created_at, updated_at, deleted_at
             ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)
             ON CONFLICT(kind, slug) DO UPDATE SET
                title=excluded.title,
                description=excluded.description,
                payload_json=excluded.payload_json,
                secret_redacted=excluded.secret_redacted,
                enabled=excluded.enabled,
                updated_at=excluded.updated_at,
                deleted_at=excluded.deleted_at",
            params![
                item.id,
                item.kind,
                item.slug,
                item.title,
                item.description,
                serde_json::to_string(&item.payload)?,
                if item.secret_redacted { 1 } else { 0 },
                if item.enabled { 1 } else { 0 },
                item.created_at.to_rfc3339(),
                item.updated_at.to_rfc3339(),
                item.deleted_at.map(|d| d.to_rfc3339()),
            ],
        )?;
        Ok(true)
    }

    pub fn list_vault_configs(&self, kind: Option<&str>, include_deleted: bool) -> Result<Vec<VaultConfigItem>> {
        let conn = self.conn.lock().unwrap();
        let mut out = Vec::new();
        let deleted_clause = if include_deleted { "" } else { " AND deleted_at IS NULL" };
        if let Some(k) = kind {
            let sql = format!(
                "SELECT id, kind, slug, title, description, payload_json, secret_redacted,
                        enabled, created_at, updated_at, deleted_at
                 FROM vault_configs WHERE kind = ?1{deleted_clause} ORDER BY title ASC"
            );
            let mut stmt = conn.prepare(&sql)?;
            for r in stmt.query_map(params![k], row_to_vault_config)? {
                out.push(r?);
            }
        } else {
            let sql = format!(
                "SELECT id, kind, slug, title, description, payload_json, secret_redacted,
                        enabled, created_at, updated_at, deleted_at
                 FROM vault_configs WHERE 1=1{deleted_clause} ORDER BY kind ASC, title ASC"
            );
            let mut stmt = conn.prepare(&sql)?;
            for r in stmt.query_map([], row_to_vault_config)? {
                out.push(r?);
            }
        }
        Ok(out)
    }

    pub fn delete_vault_config(&self, id_or_slug: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let now_str = Utc::now().to_rfc3339();
        let count = conn.execute(
            "UPDATE vault_configs SET deleted_at = ?1, updated_at = ?1
             WHERE (id = ?2 OR slug = ?2) AND deleted_at IS NULL",
            params![now_str, id_or_slug],
        )?;
        Ok(count > 0)
    }

    /// Full-text search across historical conversation sessions (`messages_fts` + CJK fallback).
    pub fn search_sessions(&self, query: &str, limit: usize) -> Result<Vec<SessionSearchHit>> {
        let q = query.trim();
        if q.is_empty() {
            return Ok(vec![]);
        }
        let conn = self.conn.lock().unwrap();
        let limit = limit.clamp(1, 50) as i64;
        let fts_query = sanitize_fts_query(q);
        let mut out = Vec::new();

        if !fts_query.is_empty()
            && let Ok(mut stmt) = conn.prepare(
                "SELECT s.id, s.session_key, s.title, m.id, m.role, m.content, m.created_at
                 FROM messages_fts f
                 JOIN messages m ON m.id = f.message_id
                 JOIN sessions s ON s.id = m.session_id
                 WHERE messages_fts MATCH ?1
                 ORDER BY bm25(messages_fts), m.created_at DESC
                 LIMIT ?2",
            )
            && let Ok(rows) = stmt.query_map(params![fts_query, limit], row_to_search_hit)
        {
            out = rows.filter_map(|r| r.ok()).collect();
        }

        if out.is_empty() {
            let pattern = format!("%{q}%");
            let mut stmt = conn.prepare(
                "SELECT s.id, s.session_key, s.title, m.id, m.role, m.content, m.created_at
                 FROM messages m
                 JOIN sessions s ON s.id = m.session_id
                 WHERE m.content LIKE ?1 OR s.title LIKE ?1
                 ORDER BY m.created_at DESC
                 LIMIT ?2",
            )?;
            for r in stmt.query_map(params![pattern, limit], row_to_search_hit)? {
                out.push(r?);
            }
        }
        Ok(out)
    }

    // -------------------------------------------------------------------------
    // Cron Jobs v2 & Run History
    // -------------------------------------------------------------------------

    pub fn upsert_cron_job(&self, job: &CronJob) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO cron_jobs (
                id, name, enabled, schedule_kind, interval_secs, cron_expr, run_at,
                timezone, delete_after_run, retry_max_attempts, mode, agent_id,
                target_id, executor, workspace_path, prompt, delivery_channel_id,
                delivery_target_id, delivery_target_type, last_run_at, next_run_at,
                last_status, last_error, created_at, updated_at
             ) VALUES (
                ?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19,?20,?21,?22,?23,?24,?25
             )
             ON CONFLICT(id) DO UPDATE SET
                name=excluded.name,
                enabled=excluded.enabled,
                schedule_kind=excluded.schedule_kind,
                interval_secs=excluded.interval_secs,
                cron_expr=excluded.cron_expr,
                run_at=excluded.run_at,
                timezone=excluded.timezone,
                delete_after_run=excluded.delete_after_run,
                retry_max_attempts=excluded.retry_max_attempts,
                mode=excluded.mode,
                agent_id=excluded.agent_id,
                target_id=excluded.target_id,
                executor=excluded.executor,
                workspace_path=excluded.workspace_path,
                prompt=excluded.prompt,
                delivery_channel_id=excluded.delivery_channel_id,
                delivery_target_id=excluded.delivery_target_id,
                delivery_target_type=excluded.delivery_target_type,
                last_run_at=excluded.last_run_at,
                next_run_at=excluded.next_run_at,
                last_status=excluded.last_status,
                last_error=excluded.last_error,
                updated_at=excluded.updated_at",
            params![
                job.id,
                job.name,
                if job.enabled { 1 } else { 0 },
                serde_enum(&job.schedule_kind),
                job.interval_secs as i64,
                job.cron_expr,
                job.run_at.map(|d| d.to_rfc3339()),
                job.timezone,
                if job.delete_after_run { 1 } else { 0 },
                i64::from(job.retry_max_attempts.max(1)),
                serde_enum(&job.mode),
                job.agent_id,
                job.target_id,
                job.executor,
                job.workspace_path,
                job.prompt,
                job.delivery_channel_id,
                job.delivery_target_id,
                job.delivery_target_type,
                job.last_run_at.map(|d| d.to_rfc3339()),
                job.next_run_at.to_rfc3339(),
                job.last_status,
                job.last_error,
                job.created_at.to_rfc3339(),
                job.updated_at.to_rfc3339(),
            ],
        )?;
        Ok(())
    }

    pub fn list_cron_jobs(&self) -> Result<Vec<CronJob>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, name, enabled, schedule_kind, interval_secs, cron_expr, run_at,
                    timezone, delete_after_run, retry_max_attempts, mode, agent_id,
                    target_id, executor, workspace_path, prompt, delivery_channel_id,
                    delivery_target_id, delivery_target_type, last_run_at, next_run_at,
                    last_status, last_error, created_at, updated_at
             FROM cron_jobs ORDER BY created_at ASC",
        )?;
        let mut out = Vec::new();
        for r in stmt.query_map([], row_to_cron_job)? {
            out.push(r?);
        }
        Ok(out)
    }

    /// Lists all scheduled tasks bound to the specified Bot ID. Legacy rows with
    /// empty/NULL `agent_id` belong to `"assistant"`.
    pub fn list_cron_jobs_for_agent(&self, agent_id: &str) -> Result<Vec<CronJob>> {
        let target = agent_id.trim();
        let all = self.list_cron_jobs()?;
        if target.is_empty() {
            return Ok(all);
        }
        Ok(all
            .into_iter()
            .filter(|j| j.effective_agent_id().eq_ignore_ascii_case(target))
            .collect())
    }

    pub fn get_cron_job(&self, id_or_name: &str) -> Result<Option<CronJob>> {
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            "SELECT id, name, enabled, schedule_kind, interval_secs, cron_expr, run_at,
                    timezone, delete_after_run, retry_max_attempts, mode, agent_id,
                    target_id, executor, workspace_path, prompt, delivery_channel_id,
                    delivery_target_id, delivery_target_type, last_run_at, next_run_at,
                    last_status, last_error, created_at, updated_at
             FROM cron_jobs WHERE id = ?1 OR name = ?1 LIMIT 1",
            params![id_or_name],
            row_to_cron_job,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn due_cron_jobs(&self, now: DateTime<Utc>) -> Result<Vec<CronJob>> {
        let all = self.list_cron_jobs()?;
        Ok(all
            .into_iter()
            .filter(|j| j.enabled && j.next_run_at <= now)
            .collect())
    }

    pub fn record_cron_run(
        &self,
        job_id: &str,
        status: &str,
        error: Option<&str>,
        next_run_at: DateTime<Utc>,
        disable_after: bool,
    ) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        let now_str = Utc::now().to_rfc3339();
        conn.execute(
            "UPDATE cron_jobs SET last_run_at = ?1, next_run_at = ?2, last_status = ?3,
             last_error = ?4, enabled = CASE WHEN ?5 = 1 THEN 0 ELSE enabled END,
             updated_at = ?1 WHERE id = ?6",
            params![
                now_str,
                next_run_at.to_rfc3339(),
                status,
                error,
                if disable_after { 1 } else { 0 },
                job_id
            ],
        )?;
        Ok(())
    }

    pub fn insert_cron_run(
        &self,
        job_id: &str,
        session_id: Option<&str>,
        attempt: u32,
    ) -> Result<i64> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO cron_runs (job_id, session_id, status, attempt, duration_ms, started_at)
             VALUES (?1,?2,'running',?3,0,?4)",
            params![job_id, session_id, i64::from(attempt), Utc::now().to_rfc3339()],
        )?;
        Ok(conn.last_insert_rowid())
    }

    pub fn finish_cron_run(
        &self,
        run_id: i64,
        status: &str,
        duration_ms: i64,
        output: Option<&str>,
        error: Option<&str>,
    ) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE cron_runs SET status = ?1, duration_ms = ?2, output = ?3, error = ?4, finished_at = ?5
             WHERE id = ?6",
            params![status, duration_ms, output, error, Utc::now().to_rfc3339(), run_id],
        )?;
        Ok(())
    }

    pub fn list_cron_runs(&self, job_id: &str, limit: usize) -> Result<Vec<CronRun>> {
        let conn = self.conn.lock().unwrap();
        let limit = limit.clamp(1, 100) as i64;
        let mut stmt = conn.prepare(
            "SELECT id, job_id, session_id, status, attempt, duration_ms, output, error, started_at, finished_at
             FROM cron_runs WHERE job_id = ?1 ORDER BY id DESC LIMIT ?2",
        )?;
        let mut out = Vec::new();
        for r in stmt.query_map(params![job_id, limit], row_to_cron_run)? {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn get_cron_run(&self, run_id: i64) -> Result<Option<CronRun>> {
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            "SELECT id, job_id, session_id, status, attempt, duration_ms, output, error, started_at, finished_at
             FROM cron_runs WHERE id = ?1",
            params![run_id],
            row_to_cron_run,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn toggle_cron_job(&self, id_or_name: &str, enabled: bool) -> Result<Option<CronJob>> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE cron_jobs SET enabled = ?1, updated_at = ?2 WHERE id = ?3 OR name = ?3",
            params![if enabled { 1 } else { 0 }, Utc::now().to_rfc3339(), id_or_name],
        )?;
        drop(conn);
        self.get_cron_job(id_or_name)
    }

    pub fn delete_cron_job(&self, id_or_name: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let count = conn.execute(
            "DELETE FROM cron_jobs WHERE id = ?1 OR name = ?1",
            params![id_or_name],
        )?;
        Ok(count > 0)
    }

    /// Idempotently backfills `user` and `assistant` messages for historical
    /// `cron_runs` whose sessions were created before `execute_cron_job` started
    /// persisting messages into the `messages` table. Preserves the original
    /// `started_at` / `finished_at` timestamps so `bot_transcript` can match and
    /// enrich backing CLI transcripts, and never alters `sessions.updated_at`.
    pub fn backfill_missing_cron_messages(&self) -> Result<usize> {
        let conn = self.conn.lock().unwrap();
        struct LegacyCronRunRow {
            run_id: i64,
            job_id: String,
            job_name: String,
            job_prompt: String,
            job_mode: String,
            session_id: String,
            session_executor: Option<String>,
            status: String,
            attempt: i64,
            output: Option<String>,
            error: Option<String>,
            started_at: String,
            finished_at: Option<String>,
        }

        let mut stmt = conn.prepare(
            "SELECT r.id, r.job_id, j.name, j.prompt, j.mode, r.session_id,
                    s.default_executor, r.status, r.attempt, r.output, r.error,
                    r.started_at, r.finished_at
             FROM cron_runs r
             INNER JOIN cron_jobs j ON j.id = r.job_id
             INNER JOIN sessions s ON s.id = r.session_id
             WHERE r.session_id IS NOT NULL
               AND r.status != 'running'
               AND r.id = (
                   SELECT MAX(r2.id)
                   FROM cron_runs r2
                   WHERE r2.job_id = r.job_id AND r2.session_id = r.session_id
               )
               AND NOT EXISTS (
                   SELECT 1 FROM messages m
                   WHERE m.session_id = r.session_id
                     AND (
                         m.metadata_json LIKE '%\"cron_job_id\"%'
                         OR m.created_at <= COALESCE(r.finished_at, r.started_at)
                     )
               )
             ORDER BY r.id ASC",
        )?;

        let rows: Vec<LegacyCronRunRow> = stmt
            .query_map([], |r| {
                Ok(LegacyCronRunRow {
                    run_id: r.get(0)?,
                    job_id: r.get(1)?,
                    job_name: r.get(2)?,
                    job_prompt: r.get(3)?,
                    job_mode: r.get(4)?,
                    session_id: r.get(5)?,
                    session_executor: r.get(6)?,
                    status: r.get(7)?,
                    attempt: r.get(8)?,
                    output: r.get(9)?,
                    error: r.get(10)?,
                    started_at: r.get(11)?,
                    finished_at: r.get(12)?,
                })
            })?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        drop(stmt);

        let mut inserted = 0usize;
        for row in rows {
            let user_meta = serde_json::json!({
                "source": "cron",
                "cron_job_id": row.job_id,
                "cron_job_name": row.job_name,
                "backfilled": true,
            });
            conn.execute(
                "INSERT INTO messages (id, session_id, turn_id, role, content, metadata_json, created_at)
                 VALUES (?1, ?2, NULL, 'user', ?3, ?4, ?5)",
                params![
                    Uuid::new_v4().to_string(),
                    row.session_id,
                    row.job_prompt,
                    serde_json::to_string(&user_meta)?,
                    row.started_at,
                ],
            )?;
            inserted += 1;

            let assistant_content = match row.status.as_str() {
                "ok" => row
                    .output
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string),
                "canceled" => Some(
                    row.error
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("Stopped by user.")
                        .to_string(),
                ),
                "failed" => {
                    let err_text = row
                        .error
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("Unknown error");
                    Some(format!("Scheduled task failed: {err_text}"))
                }
                _ => row
                    .output
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string),
            };

            if let Some(content) = assistant_content {
                let mut assistant_meta = serde_json::json!({
                    "source": "cron",
                    "cron_job_id": row.job_id,
                    "cron_run_id": row.run_id,
                    "cron_attempt": row.attempt,
                    "cron_status": row.status,
                    "backfilled": true,
                });
                if row.job_mode == "coordinator"
                    && let Some(cli) = row
                        .session_executor
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                {
                    assistant_meta["coordinator_cli"] = serde_json::Value::String(cli.to_string());
                }
                if let Some(err) = row.error.as_deref().filter(|s| !s.trim().is_empty()) {
                    assistant_meta["error"] = serde_json::Value::String(err.to_string());
                }
                let assistant_ts = row.finished_at.as_deref().unwrap_or(&row.started_at);
                conn.execute(
                    "INSERT INTO messages (id, session_id, turn_id, role, content, metadata_json, created_at)
                     VALUES (?1, ?2, NULL, 'assistant', ?3, ?4, ?5)",
                    params![
                        Uuid::new_v4().to_string(),
                        row.session_id,
                        content,
                        serde_json::to_string(&assistant_meta)?,
                        assistant_ts,
                    ],
                )?;
                inserted += 1;
            }
        }
        Ok(inserted)
    }

    // -------------------------------------------------------------------------
    // Append-Only Event Stream (SSE Replay & Audit)
    // -------------------------------------------------------------------------

    pub fn append_event(
        &self,
        event_type: &str,
        session_id: Option<&str>,
        dispatch_id: Option<&str>,
        target_id: Option<&str>,
        payload: serde_json::Value,
    ) -> Result<EventRecord> {
        let conn = self.conn.lock().unwrap();
        let now = Utc::now();
        conn.execute(
            "INSERT INTO events (event_type, session_id, dispatch_id, target_id, payload_json, created_at)
             VALUES (?1,?2,?3,?4,?5,?6)",
            params![
                event_type,
                session_id,
                dispatch_id,
                target_id,
                serde_json::to_string(&payload)?,
                now.to_rfc3339(),
            ],
        )?;
        let seq = conn.last_insert_rowid();
        Ok(EventRecord {
            seq,
            event_type: event_type.to_string(),
            session_id: session_id.map(ToString::to_string),
            dispatch_id: dispatch_id.map(ToString::to_string),
            target_id: target_id.map(ToString::to_string),
            payload,
            created_at: now,
        })
    }

    pub fn list_events_since(&self, since_seq: i64, limit: usize) -> Result<Vec<EventRecord>> {
        let conn = self.conn.lock().unwrap();
        let limit = limit.clamp(1, 500) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, event_type, session_id, dispatch_id, target_id, payload_json, created_at
             FROM events WHERE seq > ?1 ORDER BY seq ASC LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![since_seq, limit], |r| {
            let payload_raw: String = r.get(5)?;
            let created_raw: String = r.get(6)?;
            Ok(EventRecord {
                seq: r.get(0)?,
                event_type: r.get(1)?,
                session_id: r.get(2)?,
                dispatch_id: r.get(3)?,
                target_id: r.get(4)?,
                payload: serde_json::from_str(&payload_raw).unwrap_or(serde_json::json!({})),
                created_at: parse_dt(&created_raw),
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    /// Returns the most recent `limit` events ordered chronologically (oldest to newest),
    /// used to seed a fresh SSE client without replaying ancient history from seq 1.
    pub fn list_latest_events(&self, limit: usize) -> Result<Vec<EventRecord>> {
        let conn = self.conn.lock().unwrap();
        let limit = limit.clamp(1, 500) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, event_type, session_id, dispatch_id, target_id, payload_json, created_at
             FROM events ORDER BY seq DESC LIMIT ?1",
        )?;
        let rows = stmt.query_map(params![limit], |r| {
            let payload_raw: String = r.get(5)?;
            let created_raw: String = r.get(6)?;
            Ok(EventRecord {
                seq: r.get(0)?,
                event_type: r.get(1)?,
                session_id: r.get(2)?,
                dispatch_id: r.get(3)?,
                target_id: r.get(4)?,
                payload: serde_json::from_str(&payload_raw).unwrap_or(serde_json::json!({})),
                created_at: parse_dt(&created_raw),
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        out.reverse();
        Ok(out)
    }

    /// Returns the newest AdeckDaemon lifecycle events (newest first), excluding
    /// noisy passive host CLI observations and unattributed passive hooks.
    pub fn list_recent_debug_events(&self, limit: usize) -> Result<Vec<EventRecord>> {
        let conn = self.conn.lock().unwrap();
        let limit = limit.clamp(1, 500) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, event_type, session_id, dispatch_id, target_id, payload_json, created_at
             FROM events
             WHERE event_type != 'passive_session.updated'
               AND event_type != 'turn.delta'
               AND NOT (event_type LIKE 'hook.%' AND (session_id IS NULL OR session_id = '') AND (dispatch_id IS NULL OR dispatch_id = ''))
             ORDER BY seq DESC
             LIMIT ?1",
        )?;
        let rows = stmt.query_map(params![limit], |r| {
            let payload_raw: String = r.get(5)?;
            let created_raw: String = r.get(6)?;
            Ok(EventRecord {
                seq: r.get(0)?,
                event_type: r.get(1)?,
                session_id: r.get(2)?,
                dispatch_id: r.get(3)?,
                target_id: r.get(4)?,
                payload: serde_json::from_str(&payload_raw).unwrap_or(serde_json::json!({})),
                created_at: parse_dt(&created_raw),
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    /// Returns recent persisted coordinator turn lifecycle events (newest first)
    /// so the execution broker can rehydrate recent turn snapshots after restart.
    pub fn list_recent_coordinator_turn_events(&self, limit: usize) -> Result<Vec<EventRecord>> {
        let conn = self.conn.lock().unwrap();
        let limit = limit.clamp(1, 200) as i64;
        let mut stmt = conn.prepare(
            "SELECT seq, event_type, session_id, dispatch_id, target_id, payload_json, created_at
             FROM events
             WHERE event_type IN ('turn.started', 'turn.completed', 'turn.error', 'turn.stopped')
             ORDER BY seq DESC
             LIMIT ?1",
        )?;
        let rows = stmt.query_map(params![limit], |r| {
            let payload_raw: String = r.get(5)?;
            let created_raw: String = r.get(6)?;
            Ok(EventRecord {
                seq: r.get(0)?,
                event_type: r.get(1)?,
                session_id: r.get(2)?,
                dispatch_id: r.get(3)?,
                target_id: r.get(4)?,
                payload: serde_json::from_str(&payload_raw).unwrap_or(serde_json::json!({})),
                created_at: parse_dt(&created_raw),
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    /// Removes legacy debug/telemetry rows from the SQLite `events` table now that
    /// event logs live in the bounded Cache rotating log ring. Reclaims freed
    /// pages via `VACUUM` + `wal_checkpoint(TRUNCATE)` when a meaningful backlog
    /// was purged so previously bloated `state.db` files shrink on disk.
    pub fn prune_legacy_events(&self) -> Result<usize> {
        let conn = self.conn.lock().unwrap();
        let existing: i64 = conn.query_row("SELECT COUNT(*) FROM events", [], |r| r.get(0))?;
        if existing <= 0 {
            return Ok(0);
        }
        let deleted = conn.execute("DELETE FROM events", [])?;
        if deleted >= 200 {
            let _ = conn.execute_batch("VACUUM; PRAGMA wal_checkpoint(TRUNCATE);");
        }
        Ok(deleted)
    }

    // -------------------------------------------------------------------------
    // Runtime Settings (Canonical Defaults Shared by Mac App, Bots, CLI & Cron)
    // -------------------------------------------------------------------------

    pub fn get_runtime_setting(&self, key: &str) -> Result<Option<String>> {
        let conn = self.conn.lock().unwrap();
        let val = conn
            .query_row(
                "SELECT value FROM runtime_settings WHERE key = ?1",
                params![key],
                |r| r.get::<_, String>(0),
            )
            .optional()?;
        Ok(val)
    }

    pub fn set_runtime_setting(&self, key: &str, value: Option<&str>) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        let trimmed = value.map(str::trim).filter(|s| !s.is_empty());
        match trimmed {
            Some(val) => {
                let now = Utc::now().to_rfc3339();
                conn.execute(
                    "INSERT INTO runtime_settings (key, value, updated_at)
                     VALUES (?1, ?2, ?3)
                     ON CONFLICT(key) DO UPDATE SET
                        value = excluded.value,
                        updated_at = excluded.updated_at",
                    params![key, val, now],
                )?;
            }
            None => {
                conn.execute("DELETE FROM runtime_settings WHERE key = ?1", params![key])?;
            }
        }
        Ok(())
    }

    pub fn load_runtime_defaults(&self) -> Result<RuntimeDefaults> {
        let turn_timeout_minutes = self
            .get_runtime_setting("turn_timeout_minutes")?
            .and_then(|raw| raw.trim().parse::<u64>().ok())
            .map(|mins| mins.min(MAX_TURN_TIMEOUT_MINUTES));
        let runtime_home_auto_cleanup_enabled = self
            .get_runtime_setting("runtime_home_auto_cleanup_enabled")?
            .and_then(|raw| match raw.trim().to_ascii_lowercase().as_str() {
                "true" | "1" | "yes" | "on" => Some(true),
                "false" | "0" | "no" | "off" => Some(false),
                _ => None,
            });
        let runtime_home_ttl_days = self
            .get_runtime_setting("runtime_home_ttl_days")?
            .and_then(|raw| raw.trim().parse::<u64>().ok())
            .map(|days| days.min(MAX_RUNTIME_HOME_TTL_DAYS));
        Ok(RuntimeDefaults {
            default_coordinator_cli: self.get_runtime_setting("default_coordinator_cli")?,
            default_model: self.get_runtime_setting("default_model")?,
            default_reasoning_effort: self.get_runtime_setting("default_reasoning_effort")?,
            default_permission_mode: self.get_runtime_setting("default_permission_mode")?,
            default_workspace: self.get_runtime_setting("default_workspace")?,
            permission_policy: self.get_runtime_setting("permission_policy")?,
            turn_timeout_minutes,
            runtime_home_auto_cleanup_enabled,
            runtime_home_ttl_days,
        })
    }

    // ------------------------------------------------------------------
    // Custom ACP Agents (supplemental Agent Client Protocol adapters)
    // ------------------------------------------------------------------

    pub fn list_acp_agents(&self) -> Result<Vec<AcpAgentConfig>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, display_name, command, args_json, env_json, runtime_home_env, enabled, created_at, updated_at
             FROM acp_agents
             ORDER BY id ASC",
        )?;
        let rows = stmt
            .query_map([], row_to_acp_agent)?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    pub fn get_acp_agent(&self, id: &str) -> Result<Option<AcpAgentConfig>> {
        let normalized = normalize_acp_agent_id(id);
        if normalized.is_empty() {
            return Ok(None);
        }
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            "SELECT id, display_name, command, args_json, env_json, runtime_home_env, enabled, created_at, updated_at
             FROM acp_agents
             WHERE id = ?1",
            params![normalized],
            row_to_acp_agent,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn upsert_acp_agent(&self, cfg: &AcpAgentConfig) -> Result<AcpAgentConfig> {
        let id = validate_acp_agent_id(&cfg.id)?;
        let command = cfg.command.trim();
        if command.is_empty() || command.contains('\0') {
            bail!("ACP agent command must be non-empty and must not contain NUL bytes");
        }
        for arg in &cfg.args {
            if arg.contains('\0') {
                bail!("ACP agent args must not contain NUL bytes");
            }
        }
        for (k, v) in &cfg.env {
            if k.trim().is_empty() || k.contains('\0') || k.contains('=') || v.contains('\0') {
                bail!("invalid ACP agent environment variable entry '{k}'");
            }
        }
        let display_name = if cfg.display_name.trim().is_empty() {
            id.clone()
        } else {
            cfg.display_name.trim().to_string()
        };
        let runtime_home_env = cfg
            .runtime_home_env
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.to_string());
        let now = Utc::now();
        let existing = self.get_acp_agent(&id)?;
        let created_at = existing.map(|e| e.created_at).unwrap_or(now);
        let args_json = serde_json::to_string(&cfg.args)?;
        let env_json = serde_json::to_string(&cfg.env)?;

        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO acp_agents (id, display_name, command, args_json, env_json, runtime_home_env, enabled, created_at, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
             ON CONFLICT(id) DO UPDATE SET
                 display_name = excluded.display_name,
                 command = excluded.command,
                 args_json = excluded.args_json,
                 env_json = excluded.env_json,
                 runtime_home_env = excluded.runtime_home_env,
                 enabled = excluded.enabled,
                 updated_at = excluded.updated_at",
            params![
                id,
                display_name,
                command,
                args_json,
                env_json,
                runtime_home_env,
                if cfg.enabled { 1i64 } else { 0i64 },
                created_at.to_rfc3339(),
                now.to_rfc3339(),
            ],
        )?;
        Ok(AcpAgentConfig {
            id,
            display_name,
            command: command.to_string(),
            args: cfg.args.clone(),
            env: cfg.env.clone(),
            runtime_home_env,
            enabled: cfg.enabled,
            created_at,
            updated_at: now,
        })
    }

    pub fn delete_acp_agent(&self, id: &str) -> Result<bool> {
        let normalized = normalize_acp_agent_id(id);
        if normalized.is_empty() {
            return Ok(false);
        }
        let conn = self.conn.lock().unwrap();
        let affected = conn.execute("DELETE FROM acp_agents WHERE id = ?1", params![normalized])?;
        Ok(affected > 0)
    }
}

/// Default coordinator turn timeout in minutes (0 = no timeout).
pub const DEFAULT_TURN_TIMEOUT_MINUTES: u64 = 30;
/// Maximum configurable coordinator turn timeout in minutes (24 hours).
pub const MAX_TURN_TIMEOUT_MINUTES: u64 = 1440;
/// Default toggle for automatic background runtime-home TTL cleanup (OFF by default).
pub const DEFAULT_RUNTIME_HOME_AUTO_CLEANUP_ENABLED: bool = false;
/// Default runtime-home TTL in days when automatic cleanup is enabled.
pub const DEFAULT_RUNTIME_HOME_TTL_DAYS: u64 = 7;
/// Maximum configurable runtime-home TTL in days.
pub const MAX_RUNTIME_HOME_TTL_DAYS: u64 = 365;

/// Persisted user-configured runtime defaults stored in `runtime_settings`.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct RuntimeDefaults {
    pub default_coordinator_cli: Option<String>,
    pub default_model: Option<String>,
    #[serde(default)]
    pub default_reasoning_effort: Option<String>,
    #[serde(default)]
    pub default_permission_mode: Option<String>,
    pub default_workspace: Option<String>,
    pub permission_policy: Option<String>,
    #[serde(default)]
    pub turn_timeout_minutes: Option<u64>,
    #[serde(default)]
    pub runtime_home_auto_cleanup_enabled: Option<bool>,
    #[serde(default)]
    pub runtime_home_ttl_days: Option<u64>,
}

/// Input specification for a single ticket inside a DAG orchestration request.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct TicketSpec {
    pub ticket_key: String,
    pub title: String,
    pub prompt: String,
    #[serde(default = "default_target")]
    pub target_id: String,
    pub executor: String,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default = "default_surface")]
    pub surface: ExecutionSurface,
    #[serde(default = "default_worktree_policy")]
    pub worktree_policy: WorktreePolicy,
    #[serde(default)]
    pub depends_on: Vec<String>,
}

fn default_target() -> String {
    "local".to_string()
}

fn default_surface() -> ExecutionSurface {
    ExecutionSurface::Headless
}

fn default_worktree_policy() -> WorktreePolicy {
    WorktreePolicy::Auto
}

fn validate_dag_acyclic(specs: &[TicketSpec]) -> Result<()> {
    use std::collections::{HashMap, HashSet, VecDeque};

    let mut known = HashSet::new();
    for s in specs {
        if s.ticket_key.trim().is_empty() {
            bail!("ticket_key must not be empty");
        }
        if !known.insert(s.ticket_key.as_str()) {
            bail!("duplicate ticket_key: {}", s.ticket_key);
        }
    }

    let mut indegree: HashMap<&str, usize> = specs.iter().map(|s| (s.ticket_key.as_str(), 0)).collect();
    let mut adj: HashMap<&str, Vec<&str>> = HashMap::new();
    for s in specs {
        for dep in &s.depends_on {
            if !known.contains(dep.as_str()) {
                bail!("ticket '{}' depends on unknown ticket '{}'", s.ticket_key, dep);
            }
            if dep == &s.ticket_key {
                bail!("ticket '{}' cannot depend on itself", s.ticket_key);
            }
            *indegree.entry(s.ticket_key.as_str()).or_insert(0) += 1;
            adj.entry(dep.as_str()).or_default().push(s.ticket_key.as_str());
        }
    }

    let mut queue: VecDeque<&str> = indegree
        .iter()
        .filter(|(_, deg)| **deg == 0)
        .map(|(k, _)| *k)
        .collect();
    let mut visited = 0usize;
    while let Some(node) = queue.pop_front() {
        visited += 1;
        if let Some(children) = adj.get(node) {
            for &child in children {
                let entry = indegree.get_mut(child).unwrap();
                *entry -= 1;
                if *entry == 0 {
                    queue.push_back(child);
                }
            }
        }
    }
    if visited != specs.len() {
        bail!("ticket dependency graph contains a cycle");
    }
    Ok(())
}

fn serde_enum<T: serde::Serialize>(val: &T) -> String {
    serde_json::to_value(val)
        .ok()
        .and_then(|v| v.as_str().map(ToString::to_string))
        .unwrap_or_default()
}

fn deser_enum<T: serde::de::DeserializeOwned>(raw: &str, fallback: T) -> T {
    serde_json::from_value(serde_json::Value::String(raw.to_string())).unwrap_or(fallback)
}

fn parse_dt(raw: &str) -> DateTime<Utc> {
    DateTime::parse_from_rfc3339(raw)
        .map(|d| d.with_timezone(&Utc))
        .unwrap_or_else(|_| Utc::now())
}

fn parse_dispatch_state(raw: &str) -> DispatchState {
    deser_enum(raw, DispatchState::Preparing)
}

fn row_to_target(r: &rusqlite::Row<'_>) -> rusqlite::Result<Target> {
    let kind_raw: String = r.get(2)?;
    let inject_raw: String = r.get(8)?;
    let auto_connect: i64 = r.get(9)?;
    let status_raw: String = r.get(11)?;
    let caps_raw: String = r.get(13)?;
    let created_raw: String = r.get(14)?;
    let updated_raw: String = r.get(15)?;
    let port: Option<i64> = r.get(5)?;
    Ok(Target {
        id: r.get(0)?,
        name: r.get(1)?,
        kind: deser_enum(&kind_raw, TargetKind::Ssh),
        host: r.get(3)?,
        user: r.get(4)?,
        port: port.and_then(|p| u16::try_from(p).ok()),
        identity_file: r.get(6)?,
        auth_socket: r.get(7)?,
        inject_mode: deser_enum(&inject_raw, InjectMode::Both),
        auto_connect: auto_connect != 0,
        remote_socket_path: r.get(10)?,
        status: deser_enum(&status_raw, TargetStatus::Disconnected),
        last_error: r.get(12)?,
        capabilities: serde_json::from_str(&caps_raw).unwrap_or_default(),
        created_at: parse_dt(&created_raw),
        updated_at: parse_dt(&updated_raw),
    })
}

fn row_to_channel(r: &rusqlite::Row<'_>) -> rusqlite::Result<Channel> {
    let kind_raw: String = r.get(2)?;
    let kind = deser_enum(&kind_raw, ChannelKind::Webhook);
    let enabled: i64 = r.get(3)?;
    let cfg_raw: String = r.get(4)?;
    let created_raw: String = r.get(9)?;
    let updated_raw: String = r.get(10)?;
    Ok(Channel {
        id: r.get(0)?,
        name: r.get(1)?,
        kind,
        enabled: enabled != 0,
        config: serde_json::from_str(&cfg_raw).unwrap_or(serde_json::json!({})),
        agent_id: r.get(5)?,
        default_target_id: r.get(6)?,
        default_executor: r.get(7)?,
        status: r.get(8)?,
        capabilities: kind.capabilities().clone(),
        created_at: parse_dt(&created_raw),
        updated_at: parse_dt(&updated_raw),
    })
}

fn row_to_session(r: &rusqlite::Row<'_>) -> rusqlite::Result<Session> {
    let kind_raw: String = r.get(3)?;
    let reply_raw: String = r.get(5)?;
    let created_raw: String = r.get(14)?;
    let updated_raw: String = r.get(15)?;
    Ok(Session {
        id: r.get(0)?,
        session_key: r.get(1)?,
        channel_id: r.get(2)?,
        channel_kind: deser_enum(&kind_raw, ChannelKind::Cli),
        agent_id: r.get(4)?,
        reply_target: serde_json::from_str(&reply_raw).unwrap_or(serde_json::json!({})),
        title: r.get(6)?,
        runtime_home_digest: r.get(7)?,
        default_target_id: r.get(8)?,
        default_workspace: r.get(9)?,
        default_executor: r.get(10)?,
        coordinator_cli_session_id: r.get(11)?,
        active_project_id: r.get(12)?,
        state: r.get(13)?,
        created_at: parse_dt(&created_raw),
        updated_at: parse_dt(&updated_raw),
    })
}

fn row_to_cron_job(r: &rusqlite::Row<'_>) -> rusqlite::Result<CronJob> {
    let enabled: i64 = r.get(2)?;
    let sched_raw: String = r.get(3)?;
    let interval: i64 = r.get(4)?;
    let run_at_raw: Option<String> = r.get(6)?;
    let delete_after: i64 = r.get(8)?;
    let retries: i64 = r.get(9)?;
    let mode_raw: String = r.get(10)?;
    let last_run_raw: Option<String> = r.get(19)?;
    let next_run_raw: String = r.get(20)?;
    let created_raw: String = r.get(23)?;
    let updated_raw: String = r.get(24)?;
    Ok(CronJob {
        id: r.get(0)?,
        name: r.get(1)?,
        enabled: enabled != 0,
        schedule_kind: deser_enum(&sched_raw, CronScheduleKind::Interval),
        interval_secs: u64::try_from(interval).unwrap_or(60).max(10),
        cron_expr: r.get(5)?,
        run_at: run_at_raw.map(|s| parse_dt(&s)),
        timezone: r.get(7)?,
        delete_after_run: delete_after != 0,
        retry_max_attempts: u32::try_from(retries).unwrap_or(1).max(1),
        mode: deser_enum(&mode_raw, CronMode::Dispatch),
        agent_id: r.get(11)?,
        target_id: r.get(12)?,
        executor: r.get(13)?,
        workspace_path: r.get(14)?,
        prompt: r.get(15)?,
        delivery_channel_id: r.get(16)?,
        delivery_target_id: r.get(17)?,
        delivery_target_type: r.get(18)?,
        last_run_at: last_run_raw.map(|s| parse_dt(&s)),
        next_run_at: parse_dt(&next_run_raw),
        last_status: r.get(21)?,
        last_error: r.get(22)?,
        created_at: parse_dt(&created_raw),
        updated_at: parse_dt(&updated_raw),
    })
}

fn row_to_cron_run(r: &rusqlite::Row<'_>) -> rusqlite::Result<CronRun> {
    let attempt: i64 = r.get(4)?;
    let started_raw: String = r.get(8)?;
    let finished_raw: Option<String> = r.get(9)?;
    Ok(CronRun {
        id: r.get(0)?,
        job_id: r.get(1)?,
        session_id: r.get(2)?,
        status: r.get(3)?,
        attempt: u32::try_from(attempt).unwrap_or(1),
        duration_ms: r.get(5)?,
        output: r.get(6)?,
        error: r.get(7)?,
        started_at: parse_dt(&started_raw),
        finished_at: finished_raw.map(|s| parse_dt(&s)),
    })
}

fn row_to_acp_agent(r: &rusqlite::Row<'_>) -> rusqlite::Result<AcpAgentConfig> {
    let args_raw: String = r.get(3)?;
    let env_raw: String = r.get(4)?;
    let enabled: i64 = r.get(6)?;
    let created_raw: String = r.get(7)?;
    let updated_raw: String = r.get(8)?;
    Ok(AcpAgentConfig {
        id: r.get(0)?,
        display_name: r.get(1)?,
        command: r.get(2)?,
        args: serde_json::from_str(&args_raw).unwrap_or_default(),
        env: serde_json::from_str(&env_raw).unwrap_or_default(),
        runtime_home_env: r.get(5)?,
        enabled: enabled != 0,
        created_at: parse_dt(&created_raw),
        updated_at: parse_dt(&updated_raw),
    })
}

fn normalize_acp_agent_id(raw: &str) -> String {
    let trimmed = raw.trim().to_ascii_lowercase();
    trimmed
        .strip_prefix("acp:")
        .unwrap_or(&trimmed)
        .trim()
        .to_string()
}

fn validate_acp_agent_id(raw: &str) -> Result<String> {
    let id = normalize_acp_agent_id(raw);
    if id.is_empty() || id.len() > 64 {
        bail!("ACP agent id must be 1..=64 characters");
    }
    let valid_chars = id
        .bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'-' | b'_' | b'.'));
    let starts_alnum = id
        .bytes()
        .next()
        .map(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
        .unwrap_or(false);
    if !valid_chars || !starts_alnum {
        bail!("ACP agent id '{id}' must start with [a-z0-9] and contain only [a-z0-9._-]");
    }
    Ok(id)
}

fn row_to_agent(r: &rusqlite::Row<'_>) -> rusqlite::Result<LogicalAgent> {
    let rules_raw: String = r.get(12)?;
    let delegation_rules: Vec<BotDelegationRule> =
        serde_json::from_str(&rules_raw).unwrap_or_default();
    let enabled: i64 = r.get(13)?;
    let created_raw: String = r.get(14)?;
    let updated_raw: String = r.get(15)?;
    Ok(LogicalAgent {
        id: r.get(0)?,
        name: r.get(1)?,
        title: r.get(2)?,
        description: r.get(3)?,
        system_prompt: r.get(4)?,
        soul: r.get(5)?,
        default_target_id: r.get(6)?,
        default_executor: r.get(7)?,
        default_model: r.get(8)?,
        default_reasoning_effort: r.get(9)?,
        default_permission_mode: r.get(10)?,
        default_workspace: r.get(11)?,
        delegation_rules,
        enabled: enabled != 0,
        created_at: parse_dt(&created_raw),
        updated_at: parse_dt(&updated_raw),
    })
}

fn row_to_memory(r: &rusqlite::Row<'_>) -> rusqlite::Result<MemoryRecord> {
    let tags_raw: String = r.get(7)?;
    let pinned: i64 = r.get(12)?;
    let created_raw: String = r.get(13)?;
    let updated_raw: String = r.get(14)?;
    let deleted_raw: Option<String> = r.get(15)?;
    Ok(MemoryRecord {
        id: r.get(0)?,
        scope: r.get(1)?,
        agent_id: r.get(2)?,
        layer: r.get(3)?,
        status: r.get(4)?,
        summary: r.get(5)?,
        content: r.get(6)?,
        tags: serde_json::from_str(&tags_raw).unwrap_or_default(),
        source_agent: r.get(8)?,
        source_device: r.get(9)?,
        source_session_id: r.get(10)?,
        trust_score: r.get(11)?,
        pinned: pinned != 0,
        created_at: parse_dt(&created_raw),
        updated_at: parse_dt(&updated_raw),
        deleted_at: deleted_raw.map(|s| parse_dt(&s)),
    })
}

fn row_to_vault_config(r: &rusqlite::Row<'_>) -> rusqlite::Result<VaultConfigItem> {
    let payload_raw: String = r.get(5)?;
    let redacted: i64 = r.get(6)?;
    let enabled: i64 = r.get(7)?;
    let created_raw: String = r.get(8)?;
    let updated_raw: String = r.get(9)?;
    let deleted_raw: Option<String> = r.get(10)?;
    Ok(VaultConfigItem {
        id: r.get(0)?,
        kind: r.get(1)?,
        slug: r.get(2)?,
        title: r.get(3)?,
        description: r.get(4)?,
        payload: serde_json::from_str(&payload_raw).unwrap_or(serde_json::json!({})),
        secret_redacted: redacted != 0,
        enabled: enabled != 0,
        created_at: parse_dt(&created_raw),
        updated_at: parse_dt(&updated_raw),
        deleted_at: deleted_raw.map(|s| parse_dt(&s)),
    })
}

fn row_to_search_hit(r: &rusqlite::Row<'_>) -> rusqlite::Result<SessionSearchHit> {
    let content: String = r.get(5)?;
    let created_raw: String = r.get(6)?;
    Ok(SessionSearchHit {
        session_id: r.get(0)?,
        session_key: r.get(1)?,
        session_title: r.get(2)?,
        message_id: r.get(3)?,
        role: r.get(4)?,
        snippet: content.chars().take(240).collect(),
        created_at: parse_dt(&created_raw),
    })
}

fn sanitize_fts_query(raw: &str) -> String {
    let tokens: Vec<String> = raw
        .split_whitespace()
        .map(|tok| {
            let cleaned: String = tok
                .chars()
                .filter(|c| c.is_alphanumeric() || *c == '_')
                .collect();
            cleaned
        })
        .filter(|t| !t.is_empty())
        .map(|t| format!("\"{t}\"*"))
        .collect();
    tokens.join(" OR ")
}

fn row_to_dispatch(r: &rusqlite::Row<'_>) -> rusqlite::Result<Dispatch> {
    let surface_raw: String = r.get(7)?;
    let pid: Option<i64> = r.get(13)?;
    let attempt: i64 = r.get(15)?;
    let state_raw: String = r.get(16)?;
    let files_raw: String = r.get(23)?;
    let hb_raw: String = r.get(25)?;
    let created_raw: String = r.get(26)?;
    let updated_raw: String = r.get(27)?;
    Ok(Dispatch {
        id: r.get(0)?,
        session_id: r.get(1)?,
        project_id: r.get(2)?,
        ticket_id: r.get(3)?,
        target_id: r.get(4)?,
        executor: r.get(5)?,
        model: r.get(6)?,
        surface: deser_enum(&surface_raw, ExecutionSurface::Headless),
        workspace_path: r.get(8)?,
        worktree_path: r.get(9)?,
        runtime_home_path: r.get(10)?,
        tmux_session: r.get(11)?,
        cli_session_id: r.get(12)?,
        pid: pid.and_then(|p| u32::try_from(p).ok()),
        prompt: r.get(14)?,
        attempt: u32::try_from(attempt).unwrap_or(1),
        state: parse_dispatch_state(&state_raw),
        current_tool: r.get(17)?,
        progress_note: r.get(18)?,
        stop_reason: r.get(19)?,
        exit_code: r.get(20)?,
        summary: r.get(21)?,
        diff_stat: r.get(22)?,
        modified_files: serde_json::from_str(&files_raw).unwrap_or_default(),
        tail_output: r.get(24)?,
        last_heartbeat_at: parse_dt(&hb_raw),
        created_at: parse_dt(&created_raw),
        updated_at: parse_dt(&updated_raw),
    })
}

fn row_to_project(r: &rusqlite::Row<'_>) -> rusqlite::Result<Project> {
    let state_raw: String = r.get(5)?;
    let created_raw: String = r.get(6)?;
    let updated_raw: String = r.get(7)?;
    Ok(Project {
        id: r.get(0)?,
        session_id: r.get(1)?,
        title: r.get(2)?,
        objective: r.get(3)?,
        workspace_path: r.get(4)?,
        state: deser_enum(&state_raw, ProjectState::Planned),
        created_at: parse_dt(&created_raw),
        updated_at: parse_dt(&updated_raw),
    })
}

fn row_to_ticket(r: &rusqlite::Row<'_>) -> rusqlite::Result<Ticket> {
    let surface_raw: String = r.get(9)?;
    let wt_raw: String = r.get(10)?;
    let deps_raw: String = r.get(11)?;
    let state_raw: String = r.get(12)?;
    let created_raw: String = r.get(15)?;
    let updated_raw: String = r.get(16)?;
    Ok(Ticket {
        id: r.get(0)?,
        project_id: r.get(1)?,
        ticket_key: r.get(2)?,
        ordinal: r.get(3)?,
        title: r.get(4)?,
        prompt: r.get(5)?,
        target_id: r.get(6)?,
        executor: r.get(7)?,
        model: r.get(8)?,
        surface: deser_enum(&surface_raw, ExecutionSurface::Headless),
        worktree_policy: deser_enum(&wt_raw, WorktreePolicy::Auto),
        depends_on: serde_json::from_str(&deps_raw).unwrap_or_default(),
        state: deser_enum(&state_raw, TicketState::Planned),
        latest_dispatch_id: r.get(13)?,
        summary: r.get(14)?,
        created_at: parse_dt(&created_raw),
        updated_at: parse_dt(&updated_raw),
    })
}

fn row_to_attention(r: &rusqlite::Row<'_>) -> rusqlite::Result<Attention> {
    let kind_raw: String = r.get(4)?;
    let opts_raw: String = r.get(7)?;
    let payload_raw: String = r.get(8)?;
    let state_raw: String = r.get(9)?;
    let res_raw: Option<String> = r.get(10)?;
    let created_raw: String = r.get(11)?;
    let resolved_raw: Option<String> = r.get(12)?;
    Ok(Attention {
        id: r.get(0)?,
        session_id: r.get(1)?,
        dispatch_id: r.get(2)?,
        target_id: r.get(3)?,
        kind: deser_enum(&kind_raw, AttentionKind::PermissionRequest),
        title: r.get(5)?,
        detail: r.get(6)?,
        options: serde_json::from_str(&opts_raw).unwrap_or_default(),
        payload: serde_json::from_str(&payload_raw).unwrap_or(serde_json::json!({})),
        state: deser_enum(&state_raw, AttentionState::Open),
        resolution: res_raw.and_then(|s| serde_json::from_str(&s).ok()),
        created_at: parse_dt(&created_raw),
        resolved_at: resolved_raw.map(|s| parse_dt(&s)),
    })
}

fn row_to_passive_session(r: &rusqlite::Row<'_>) -> rusqlite::Result<PassiveHostSession> {
    let updated_raw: String = r.get(9)?;
    Ok(PassiveHostSession {
        cli_session_id: r.get(0)?,
        target_id: r.get(1)?,
        target_name: r.get(2)?,
        source: r.get(3)?,
        cwd: r.get(4)?,
        status: r.get(5)?,
        last_event: r.get(6)?,
        current_tool: r.get(7)?,
        tty: r.get(8)?,
        updated_at: parse_dt(&updated_raw),
    })
}

/// Per-turn token usage record projected from AdeckDaemon Bot `messages.metadata_json`.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize, PartialEq)]
pub struct BotTokenUsageTurn {
    pub timestamp_secs: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub call_count: u64,
    pub reports_cache: bool,
}

/// Lightweight assistant turn timestamp span for Bot token usage aggregation.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize, PartialEq)]
pub struct BotTokenUsageSpan {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub started_at_secs: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_at_secs: Option<f64>,
}

/// Canonical per-session Bot token usage bundle served by AdeckDaemon so
/// upper layers never open `~/.adeck/daemon/state.db` directly.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize, PartialEq)]
pub struct BotTokenUsageSession {
    pub session_id: String,
    pub title: String,
    pub workspace: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bot_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bot_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub executor_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub underlying_cli_session_id: Option<String>,
    pub last_modified_secs: f64,
    pub turns: Vec<BotTokenUsageTurn>,
    pub turn_spans: Vec<BotTokenUsageSpan>,
}

impl StateStore {
    /// Reads aggregated Bot coordinator token usage across all assistant turns
    /// directly from AdeckDaemon's own `state.db`.
    pub fn list_bot_token_usage_sessions(&self) -> Result<Vec<BotTokenUsageSession>> {
        let conn = self.conn.lock().unwrap();
        Self::list_bot_token_usage_sessions_from_conn(&conn)
    }

    /// Reads aggregated Bot coordinator token usage from an explicit SQLite
    /// `state.db` path in read-only mode (returns empty if the file does not exist).
    pub fn list_bot_token_usage_sessions_at(path: &Path) -> Result<Vec<BotTokenUsageSession>> {
        if !path.is_file() {
            return Ok(Vec::new());
        }
        let conn = Connection::open_with_flags(
            path,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        let _ = conn.busy_timeout(std::time::Duration::from_millis(1000));
        Self::list_bot_token_usage_sessions_from_conn(&conn)
    }

    fn list_bot_token_usage_sessions_from_conn(
        conn: &Connection,
    ) -> Result<Vec<BotTokenUsageSession>> {
        let mut stmt = conn.prepare(
            "SELECT
                s.id,
                s.title,
                s.default_workspace,
                s.default_executor,
                s.coordinator_cli_session_id,
                s.agent_id,
                COALESCE(NULLIF(TRIM(a.title), ''), NULLIF(TRIM(a.name), ''), s.agent_id, '') AS bot_name,
                s.updated_at,
                m.created_at,
                m.metadata_json
             FROM messages m
             JOIN sessions s ON s.id = m.session_id
             LEFT JOIN agents a ON a.id = s.agent_id
             WHERE m.role = 'assistant'
             ORDER BY m.created_at ASC",
        )?;

        struct Accum {
            session_id: String,
            raw_title: String,
            workspace: String,
            default_executor: Option<String>,
            cli_session_id: Option<String>,
            bot_id: Option<String>,
            bot_name: Option<String>,
            updated_at_secs: Option<f64>,
            latest_executor: Option<String>,
            turns: Vec<BotTokenUsageTurn>,
            turn_spans: Vec<BotTokenUsageSpan>,
        }

        let mut by_id: std::collections::HashMap<String, Accum> = std::collections::HashMap::new();
        let mut order: Vec<String> = Vec::new();

        let rows = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, Option<String>>(1)?,
                r.get::<_, Option<String>>(2)?,
                r.get::<_, Option<String>>(3)?,
                r.get::<_, Option<String>>(4)?,
                r.get::<_, Option<String>>(5)?,
                r.get::<_, Option<String>>(6)?,
                r.get::<_, Option<String>>(7)?,
                r.get::<_, Option<String>>(8)?,
                r.get::<_, Option<String>>(9)?,
            ))
        })?;

        let trim_opt = |opt: Option<String>| -> Option<String> {
            opt.map(|s| s.trim().to_string()).filter(|s| !s.is_empty())
        };
        let parse_ts_opt = |opt: Option<String>| -> Option<f64> {
            let raw = trim_opt(opt)?;
            DateTime::parse_from_rfc3339(&raw)
                .ok()
                .map(|dt| dt.timestamp_millis() as f64 / 1000.0)
        };

        for row in rows {
            let (
                session_id,
                raw_title,
                workspace,
                default_executor,
                cli_session_id,
                bot_id,
                bot_name,
                updated_raw,
                created_raw,
                metadata_raw,
            ) = row?;
            if session_id.trim().is_empty() {
                continue;
            }
            let updated_secs = parse_ts_opt(updated_raw);
            let created_secs = parse_ts_opt(created_raw).or(updated_secs);
            let metadata_json = metadata_raw.unwrap_or_default();

            let acc = by_id.entry(session_id.clone()).or_insert_with(|| {
                order.push(session_id.clone());
                Accum {
                    session_id: session_id.clone(),
                    raw_title: raw_title.unwrap_or_default().trim().to_string(),
                    workspace: workspace.unwrap_or_default().trim().to_string(),
                    default_executor: trim_opt(default_executor),
                    cli_session_id: trim_opt(cli_session_id),
                    bot_id: trim_opt(bot_id),
                    bot_name: trim_opt(bot_name),
                    updated_at_secs: updated_secs,
                    latest_executor: None,
                    turns: Vec::new(),
                    turn_spans: Vec::new(),
                }
            });

            acc.turn_spans.push(BotTokenUsageSpan {
                started_at_secs: created_secs,
                ended_at_secs: created_secs,
            });

            if metadata_json.contains("\"usage\"")
                && let Ok(root) = serde_json::from_str::<serde_json::Value>(&metadata_json)
            {
                if let Some(cli) = root
                    .get("coordinator_cli")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    acc.latest_executor = Some(cli.to_string());
                }
                if let Some(usage) = root.get("usage").and_then(|v| v.as_object()) {
                    let u64_val = |v: Option<&serde_json::Value>| -> u64 {
                        v.and_then(|x| {
                            x.as_u64()
                                .or_else(|| x.as_i64().filter(|&n| n > 0).map(|n| n as u64))
                                .or_else(|| x.as_f64().filter(|&f| f > 0.0).map(|f| f as u64))
                        })
                        .unwrap_or(0)
                    };
                    let input_tokens = u64_val(usage.get("input_tokens"));
                    let output_tokens = u64_val(usage.get("output_tokens"));
                    if input_tokens > 0 || output_tokens > 0 {
                        let cache_read_tokens = u64_val(
                            usage
                                .get("cached_input_tokens")
                                .or_else(|| usage.get("cache_read_tokens")),
                        );
                        let cache_write_tokens = u64_val(usage.get("cache_write_tokens"));
                        let reports_cache = usage
                            .get("reports_cache")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(cache_read_tokens > 0 || cache_write_tokens > 0);
                        let model = usage
                            .get("model")
                            .and_then(|v| v.as_str())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .map(ToString::to_string);
                        let ts = created_secs
                            .unwrap_or_else(|| Utc::now().timestamp_millis() as f64 / 1000.0);
                        acc.turns.push(BotTokenUsageTurn {
                            timestamp_secs: ts,
                            model,
                            input_tokens,
                            output_tokens,
                            cache_read_tokens,
                            cache_write_tokens,
                            call_count: 1,
                            reports_cache,
                        });
                    }
                }
            }
        }

        let now_secs = Utc::now().timestamp_millis() as f64 / 1000.0;
        let mut results = Vec::with_capacity(order.len());
        for sid in order {
            let Some(acc) = by_id.remove(&sid) else {
                continue;
            };
            if acc.turns.is_empty() {
                continue;
            }
            let latest_turn_secs = acc
                .turns
                .iter()
                .map(|t| t.timestamp_secs)
                .fold(0.0_f64, f64::max);
            let last_modified_secs = acc
                .updated_at_secs
                .unwrap_or(0.0)
                .max(latest_turn_secs);
            let effective_last_modified = if last_modified_secs > 0.0 {
                last_modified_secs
            } else {
                now_secs
            };
            let short_id: String = acc.session_id.chars().take(8).collect();
            let title = if !acc.raw_title.is_empty() {
                acc.raw_title
            } else if let Some(ref bot_name) = acc.bot_name {
                format!("#{bot_name} · {short_id}")
            } else {
                short_id
            };
            results.push(BotTokenUsageSession {
                session_id: acc.session_id,
                title,
                workspace: acc.workspace,
                bot_id: acc.bot_id,
                bot_name: acc.bot_name,
                executor_id: acc.latest_executor.or(acc.default_executor),
                underlying_cli_session_id: acc.cli_session_id,
                last_modified_secs: effective_last_modified,
                turns: acc.turns,
                turn_spans: acc.turn_spans,
            });
        }
        Ok(results)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::isolation::{SessionKey, WorkerLease};

    #[test]
    fn feishu_route_alias_resolves_same_isolated_session() {
        let store = StateStore::open_in_memory().unwrap();
        let root_key = SessionKey::feishu("default", "group", "oc_1", "om_root");
        let thread_alias = SessionKey::feishu_thread_alias("default", "group", "oc_1", "omt_99");

        let (s1, created1) = store
            .resolve_or_create_session(
                &root_key,
                std::slice::from_ref(&thread_alias),
                Some("ch-feishu"),
                ChannelKind::FeishuCli,
                &serde_json::json!({"chat_id": "oc_1", "root_id": "om_root"}),
                Some("Fix CI"),
                Some("local"),
                None,
                Some("claude"),
            )
            .unwrap();
        assert!(created1);

        // Reply referencing only thread alias lands in the exact same session.
        let (s2, created2) = store
            .resolve_or_create_session(
                &thread_alias,
                &[],
                Some("ch-feishu"),
                ChannelKind::FeishuCli,
                &serde_json::json!({"chat_id": "oc_1", "thread_id": "omt_99"}),
                None,
                None,
                None,
                None,
            )
            .unwrap();
        assert!(!created2);
        assert_eq!(s1.id, s2.id);

        // New top-level message starts a distinct isolated session.
        let other_key = SessionKey::feishu("default", "group", "oc_1", "om_other");
        let (s3, created3) = store
            .resolve_or_create_session(
                &other_key,
                &[],
                Some("ch-feishu"),
                ChannelKind::FeishuCli,
                &serde_json::json!({"chat_id": "oc_1", "root_id": "om_other"}),
                None,
                None,
                None,
                None,
            )
            .unwrap();
        assert!(created3);
        assert_ne!(s1.id, s3.id);
        assert_ne!(s1.runtime_home_digest, s3.runtime_home_digest);
    }

    #[test]
    fn dag_advances_downstream_tickets_and_rejects_cycles() {
        let store = StateStore::open_in_memory().unwrap();
        let (session, _) = store
            .resolve_or_create_session(
                "cli:dag-test",
                &[],
                None,
                ChannelKind::Cli,
                &serde_json::json!({}),
                None,
                None,
                None,
                None,
            )
            .unwrap();

        // Cycle must be rejected.
        let cyclic = vec![
            TicketSpec {
                ticket_key: "a".into(),
                title: "A".into(),
                prompt: "A".into(),
                target_id: "local".into(),
                executor: "claude".into(),
                model: None,
                surface: ExecutionSurface::Headless,
                worktree_policy: WorktreePolicy::Auto,
                depends_on: vec!["b".into()],
            },
            TicketSpec {
                ticket_key: "b".into(),
                title: "B".into(),
                prompt: "B".into(),
                target_id: "local".into(),
                executor: "codex".into(),
                model: None,
                surface: ExecutionSurface::Headless,
                worktree_policy: WorktreePolicy::Auto,
                depends_on: vec!["a".into()],
            },
        ];
        assert!(store.create_project_dag(&session.id, "Cyc", "Cyc", "/tmp", &cyclic).is_err());

        // Valid diamond/chain DAG: t1 -> (t2, t3) -> t4.
        let specs = vec![
            TicketSpec {
                ticket_key: "t1".into(),
                title: "Plan".into(),
                prompt: "Plan".into(),
                target_id: "local".into(),
                executor: "claude".into(),
                model: None,
                surface: ExecutionSurface::Headless,
                worktree_policy: WorktreePolicy::Never,
                depends_on: vec![],
            },
            TicketSpec {
                ticket_key: "t2".into(),
                title: "Backend".into(),
                prompt: "Backend".into(),
                target_id: "local".into(),
                executor: "codex".into(),
                model: None,
                surface: ExecutionSurface::Headless,
                worktree_policy: WorktreePolicy::Auto,
                depends_on: vec!["t1".into()],
            },
            TicketSpec {
                ticket_key: "t3".into(),
                title: "Tests".into(),
                prompt: "Tests".into(),
                target_id: "local".into(),
                executor: "claude".into(),
                model: None,
                surface: ExecutionSurface::Headless,
                worktree_policy: WorktreePolicy::Auto,
                depends_on: vec!["t1".into()],
            },
            TicketSpec {
                ticket_key: "t4".into(),
                title: "Verify".into(),
                prompt: "Verify".into(),
                target_id: "local".into(),
                executor: "claude".into(),
                model: None,
                surface: ExecutionSurface::Headless,
                worktree_policy: WorktreePolicy::Never,
                depends_on: vec!["t2".into(), "t3".into()],
            },
        ];
        let snap = store
            .create_project_dag(&session.id, "Ship", "Ship feature", "/tmp", &specs)
            .unwrap();
        assert_eq!(snap.tickets[0].state, TicketState::Ready);
        assert_eq!(snap.tickets[1].state, TicketState::Planned);

        // Complete t1 -> unlocks both t2 and t3 in parallel.
        let (pstate, ready) = store
            .advance_ticket_and_project(&snap.project.id, &snap.tickets[0].id, TicketState::Succeeded, Some("planned"))
            .unwrap();
        assert_eq!(pstate, ProjectState::Running);
        assert_eq!(ready.len(), 2);

        // Complete t2 -> t4 still waits for t3.
        let (_, ready2) = store
            .advance_ticket_and_project(&snap.project.id, &snap.tickets[1].id, TicketState::Succeeded, None)
            .unwrap();
        assert!(ready2.is_empty());

        // Complete t3 -> unlocks t4.
        let (_, ready3) = store
            .advance_ticket_and_project(&snap.project.id, &snap.tickets[2].id, TicketState::Succeeded, None)
            .unwrap();
        assert_eq!(ready3.len(), 1);
        assert_eq!(ready3[0].ticket_key, "t4");

        // Complete t4 -> project succeeds.
        let (final_state, _) = store
            .advance_ticket_and_project(&snap.project.id, &snap.tickets[3].id, TicketState::Succeeded, None)
            .unwrap();
        assert_eq!(final_state, ProjectState::Succeeded);
    }

    #[test]
    fn dispatch_lease_rejects_wrong_token_and_terminal_dispatches() {
        let store = StateStore::open_in_memory().unwrap();
        let (session, _) = store
            .resolve_or_create_session(
                "cli:lease-test",
                &[],
                None,
                ChannelKind::Cli,
                &serde_json::json!({}),
                None,
                None,
                None,
                None,
            )
            .unwrap();
        let lease = WorkerLease::mint("disp-1", &session.id, 1);
        let now = Utc::now();
        let disp = Dispatch {
            id: "disp-1".into(),
            session_id: session.id.clone(),
            project_id: None,
            ticket_id: None,
            target_id: "local".into(),
            executor: "claude".into(),
            model: None,
            surface: ExecutionSurface::Headless,
            workspace_path: "/tmp".into(),
            worktree_path: None,
            runtime_home_path: "/tmp/rh".into(),
            tmux_session: None,
            cli_session_id: None,
            pid: None,
            prompt: "hi".into(),
            attempt: 1,
            state: DispatchState::Running,
            current_tool: None,
            progress_note: None,
            stop_reason: None,
            exit_code: None,
            summary: None,
            diff_stat: None,
            modified_files: vec![],
            tail_output: None,
            last_heartbeat_at: now,
            created_at: now,
            updated_at: now,
        };
        store.insert_dispatch(&disp, &lease.token_hash).unwrap();
        assert!(store.verify_dispatch_lease("disp-1", &lease.token).unwrap());
        assert!(!store.verify_dispatch_lease("disp-1", "wrong-token").unwrap());

        store
            .finalize_dispatch("disp-1", DispatchState::Completed, None, Some(0), Some("done"), None, None, None)
            .unwrap();
        assert!(!store.verify_dispatch_lease("disp-1", &lease.token).unwrap());
    }

    #[test]
    fn fts5_memories_and_session_search_work_for_english_and_cjk() {
        let store = StateStore::open_in_memory().unwrap();
        // Default seeded agents exist.
        assert!(store.get_agent("assistant").unwrap().is_some());
        assert!(store.get_agent("coder").unwrap().is_some());

        let m1 = store
            .add_memory("global", None, "preference", "Prefer Rust single binaries", "Keep footprint under 10MB")
            .unwrap();
        let _m2 = store
            .add_memory("agent", Some("devops"), "context", "生产服务器巡检规范", "只读排查优先，不要直接重启线上服务")
            .unwrap();

        let hits_en = store.search_memories("Rust", None, 10).unwrap();
        assert_eq!(hits_en.len(), 1);
        assert_eq!(hits_en[0].id, m1.id);

        let hits_zh = store.search_memories("巡检", Some("devops"), 10).unwrap();
        assert_eq!(hits_zh.len(), 1);
        assert!(hits_zh[0].summary.contains("巡检"));

        // Agent-scoped memory should not leak to unrelated agent.
        let isolated = store.search_memories("巡检", Some("coder"), 10).unwrap();
        assert!(isolated.is_empty());

        // Cross-session message search.
        let (sess, _) = store
            .resolve_or_create_session(
                "cli:search-test",
                &[],
                None,
                ChannelKind::Cli,
                &serde_json::json!({}),
                Some("Deploy Notes"),
                None,
                None,
                None,
            )
            .unwrap();
        store
            .append_message(&sess.id, None, "user", "Remember to verify SSH tunnel on 198.51.100.42", &serde_json::json!({}))
            .unwrap();
        let sh = store.search_sessions("tunnel", 10).unwrap();
        assert_eq!(sh.len(), 1);
        assert_eq!(sh[0].session_id, sess.id);
    }

    #[test]
    fn list_messages_returns_newest_window_in_chronological_order() {
        let store = StateStore::open_in_memory().unwrap();
        let (sess, _) = store
            .resolve_or_create_session(
                "cli:history-window",
                &[],
                None,
                ChannelKind::Cli,
                &serde_json::json!({}),
                Some("Long Bot Session"),
                None,
                None,
                None,
            )
            .unwrap();
        for idx in 1..=25 {
            store
                .append_message(
                    &sess.id,
                    None,
                    if idx % 2 == 1 { "user" } else { "assistant" },
                    &format!("msg-{idx:02}"),
                    &serde_json::json!({}),
                )
                .unwrap();
        }
        let window = store.list_messages(&sess.id, 10).unwrap();
        let contents: Vec<&str> = window.iter().map(|m| m.content.as_str()).collect();
        assert_eq!(
            contents,
            vec![
                "msg-16", "msg-17", "msg-18", "msg-19", "msg-20",
                "msg-21", "msg-22", "msg-23", "msg-24", "msg-25",
            ]
        );
    }

    #[test]
    fn backfill_missing_cron_messages_restores_empty_and_followup_sessions_idempotently() {
        let store = StateStore::open_in_memory().unwrap();
        let now = Utc::now();
        let job = CronJob {
            id: "job-daily".to_string(),
            name: "Daily Health".to_string(),
            enabled: true,
            schedule_kind: CronScheduleKind::Cron,
            interval_secs: 86400,
            cron_expr: Some("0 3 * * *".to_string()),
            run_at: None,
            timezone: "local".to_string(),
            delete_after_run: false,
            retry_max_attempts: 2,
            mode: CronMode::Coordinator,
            agent_id: Some("assistant".to_string()),
            target_id: "local".to_string(),
            executor: "claude".to_string(),
            workspace_path: "/tmp".to_string(),
            prompt: "Run daily health check".to_string(),
            delivery_channel_id: None,
            delivery_target_id: None,
            delivery_target_type: None,
            last_run_at: None,
            next_run_at: now,
            last_status: None,
            last_error: None,
            created_at: now,
            updated_at: now,
        };
        store.upsert_cron_job(&job).unwrap();

        let make_cron_session = |tag: &str| {
            store
                .resolve_or_create_session(
                    &format!("cron:job-daily:run:{tag}"),
                    &[],
                    None,
                    ChannelKind::Cli,
                    &serde_json::json!({}),
                    Some("Cron: Daily Health"),
                    Some("local"),
                    Some("/tmp"),
                    Some("claude"),
                )
                .unwrap()
                .0
        };

        let empty_ok_session = make_cron_session("ok-empty");
        let followup_session = make_cron_session("ok-followup");
        let canceled_session = make_cron_session("canceled");
        let retry_session = make_cron_session("retry");
        let existing_session = make_cron_session("already-has-msgs");

        // 1. Completed run whose session has 0 messages.
        let r_ok = store.insert_cron_run(&job.id, Some(&empty_ok_session.id), 1).unwrap();
        store.finish_cron_run(r_ok, "ok", 1200, Some("All green"), None).unwrap();

        // 2. Completed run whose session later received a manual follow-up message.
        let r_follow = store.insert_cron_run(&job.id, Some(&followup_session.id), 1).unwrap();
        store.finish_cron_run(r_follow, "ok", 1500, Some("Initial report"), None).unwrap();
        {
            let conn = store.conn.lock().unwrap();
            conn.execute(
                "UPDATE cron_runs SET started_at = ?1, finished_at = ?2 WHERE id = ?3",
                params![
                    "2026-12-26T16:36:34+00:00",
                    "2026-12-26T16:40:44+00:00",
                    r_follow
                ],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO messages (id, session_id, turn_id, role, content, metadata_json, created_at)
                 VALUES (?1, ?2, NULL, 'user', 'follow-up', '{}', '2026-12-26T17:00:27+00:00')",
                params![Uuid::new_v4().to_string(), followup_session.id],
            )
            .unwrap();
            conn.execute(
                "UPDATE sessions SET updated_at = '2026-12-26T17:00:27+00:00' WHERE id = ?1",
                params![followup_session.id],
            )
            .unwrap();
        }

        // 3. Canceled run with 0 messages.
        let r_cancel = store.insert_cron_run(&job.id, Some(&canceled_session.id), 1).unwrap();
        store.finish_cron_run(r_cancel, "canceled", 0, None, Some("Stopped by user")).unwrap();

        // 4. Retried run in the same session: only the latest attempt should backfill.
        let r_retry_1 = store.insert_cron_run(&job.id, Some(&retry_session.id), 1).unwrap();
        store.finish_cron_run(r_retry_1, "failed", 100, None, Some("Transient")).unwrap();
        let r_retry_2 = store.insert_cron_run(&job.id, Some(&retry_session.id), 2).unwrap();
        store.finish_cron_run(r_retry_2, "ok", 900, Some("Recovered"), None).unwrap();

        // 5. Session that already contains cron messages must be skipped.
        let r_existing = store.insert_cron_run(&job.id, Some(&existing_session.id), 1).unwrap();
        store.finish_cron_run(r_existing, "ok", 500, Some("Already persisted"), None).unwrap();
        store
            .append_message(
                &existing_session.id,
                None,
                "user",
                "Run daily health check",
                &serde_json::json!({"cron_job_id": job.id}),
            )
            .unwrap();

        let inserted = store.backfill_missing_cron_messages().unwrap();
        assert_eq!(inserted, 8);

        let ok_msgs = store.list_messages(&empty_ok_session.id, 10).unwrap();
        assert_eq!(ok_msgs.len(), 2);
        assert_eq!(ok_msgs[0].role, "user");
        assert_eq!(ok_msgs[0].content, "Run daily health check");
        assert_eq!(ok_msgs[1].role, "assistant");
        assert_eq!(ok_msgs[1].content, "All green");
        assert_eq!(ok_msgs[1].metadata["coordinator_cli"], "claude");
        assert_eq!(ok_msgs[1].metadata["cron_run_id"], r_ok);

        let follow_msgs = store.list_messages(&followup_session.id, 10).unwrap();
        assert_eq!(follow_msgs.len(), 3);
        assert_eq!(follow_msgs[0].content, "Run daily health check");
        assert_eq!(follow_msgs[1].content, "Initial report");
        assert_eq!(follow_msgs[2].content, "follow-up");
        let refreshed_follow = store.get_session(&followup_session.id).unwrap().unwrap();
        assert_eq!(
            refreshed_follow.updated_at.to_rfc3339(),
            "2026-12-26T17:00:27+00:00"
        );

        let cancel_msgs = store.list_messages(&canceled_session.id, 10).unwrap();
        assert_eq!(cancel_msgs.len(), 2);
        assert_eq!(cancel_msgs[1].content, "Stopped by user");
        assert_eq!(cancel_msgs[1].metadata["cron_status"], "canceled");

        let retry_msgs = store.list_messages(&retry_session.id, 10).unwrap();
        assert_eq!(retry_msgs.len(), 2);
        assert_eq!(retry_msgs[1].content, "Recovered");
        assert_eq!(retry_msgs[1].metadata["cron_run_id"], r_retry_2);

        let existing_msgs = store.list_messages(&existing_session.id, 10).unwrap();
        assert_eq!(existing_msgs.len(), 1);

        // Second run is a no-op.
        assert_eq!(store.backfill_missing_cron_messages().unwrap(), 0);
    }

    #[test]
    fn custom_acp_agent_crud_normalizes_ids_and_validates_inputs() {
        let store = StateStore::open_in_memory().unwrap();
        let now = Utc::now();
        let mut env = std::collections::BTreeMap::new();
        env.insert("CUSTOM_FLAG".to_string(), "1".to_string());
        let saved = store
            .upsert_acp_agent(&AcpAgentConfig {
                id: "acp:My-Custom.Agent".to_string(),
                display_name: "My Custom ACP Agent".to_string(),
                command: "npx".to_string(),
                args: vec!["-y".to_string(), "@example/acp-agent".to_string()],
                env: env.clone(),
                runtime_home_env: Some("MY_AGENT_HOME".to_string()),
                enabled: true,
                created_at: now,
                updated_at: now,
            })
            .unwrap();
        assert_eq!(saved.id, "my-custom.agent");
        assert_eq!(saved.env, env);

        // Both bare ID and `acp:`-prefixed ID resolve the same record.
        let fetched = store.get_acp_agent("acp:my-custom.agent").unwrap().unwrap();
        assert_eq!(fetched.command, "npx");
        assert_eq!(store.list_acp_agents().unwrap().len(), 1);

        // Reject invalid IDs and NUL bytes.
        assert!(
            store
                .upsert_acp_agent(&AcpAgentConfig {
                    id: "../bad".to_string(),
                    display_name: "Bad".to_string(),
                    command: "echo".to_string(),
                    args: vec![],
                    env: Default::default(),
                    runtime_home_env: None,
                    enabled: true,
                    created_at: now,
                    updated_at: now,
                })
                .is_err()
        );

        assert!(store.delete_acp_agent("my-custom.agent").unwrap());
        assert!(store.get_acp_agent("my-custom.agent").unwrap().is_none());
    }

    #[test]
    fn list_bot_token_usage_sessions_aggregates_assistant_usage_turns() {
        let store = StateStore::open_in_memory().unwrap();
        let (session, _) = store
            .resolve_or_create_session(
                "ui:bot-usage-chat",
                &[],
                None,
                ChannelKind::Cli,
                &serde_json::json!({}),
                Some("Token Triage"),
                Some("local"),
                Some("/tmp/bot-ws"),
                Some("claude"),
            )
            .unwrap();
        let _ = store.update_session_coordinator_cli_session_id(&session.id, Some("cli-usage-1"));
        let _ = store.append_message(
            &session.id,
            None,
            "user",
            "Analyze usage",
            &serde_json::json!({}),
        );
        let _ = store.append_message(
            &session.id,
            None,
            "assistant",
            "Done",
            &serde_json::json!({
                "coordinator_cli": "claude",
                "usage": {
                    "input_tokens": 12000,
                    "output_tokens": 350,
                    "cached_input_tokens": 4000,
                    "cache_write_tokens": 200,
                    "model": "claude-sonnet-4-6",
                    "reports_cache": true
                }
            }),
        );

        let sessions = store.list_bot_token_usage_sessions().unwrap();
        assert_eq!(sessions.len(), 1);
        let row = &sessions[0];
        assert_eq!(row.session_id, session.id);
        assert_eq!(row.title, "Token Triage");
        assert_eq!(row.executor_id.as_deref(), Some("claude"));
        assert_eq!(row.underlying_cli_session_id.as_deref(), Some("cli-usage-1"));
        assert_eq!(row.turns.len(), 1);
        assert_eq!(row.turns[0].input_tokens, 12000);
        assert_eq!(row.turns[0].output_tokens, 350);
        assert_eq!(row.turns[0].cache_read_tokens, 4000);
        assert_eq!(row.turns[0].cache_write_tokens, 200);
        assert!(row.turns[0].reports_cache);
    }

    #[test]
    fn default_agents_seed_only_assistant_and_coder_with_delegation_policy() {
        let store = StateStore::open_in_memory().unwrap();
        let agents = store.list_agents().unwrap();
        let ids: Vec<&str> = agents.iter().map(|a| a.id.as_str()).collect();
        assert_eq!(ids, vec!["assistant", "coder"]);

        let assistant = store.get_agent("assistant").unwrap().unwrap();
        assert_eq!(assistant.delegation_rules.len(), 1);
        assert_eq!(assistant.delegation_rules[0].target_bot_id, "coder");
        assert!(assistant.delegation_rules[0].enabled);
        assert!(store.get_agent("devops").unwrap().is_none());
    }

    #[test]
    fn legacy_default_bots_migration_prunes_untouched_devops_and_upgrades_assistant() {
        let cfg = crate::bot_defaults::embedded_default_bots_config();
        let legacy_assistant = cfg.legacy_migration.legacy_system_prompts["assistant"].clone();
        let legacy_devops = cfg.legacy_migration.legacy_system_prompts["devops"].clone();
        let tmp = std::env::temp_dir().join(format!(
            "adeck-store-bot-mig-{}",
            Uuid::new_v4().simple()
        ));
        let db_path = tmp.join("state.db");
        {
            let store = StateStore::open(&db_path).unwrap();
            let now = Utc::now();
            // Simulate a legacy DB before v2 migration.
            store
                .set_runtime_setting("default_bots_v2_migrated", None)
                .unwrap();
            store
                .upsert_agent(&LogicalAgent {
                    id: "assistant".to_string(),
                    name: "assistant".to_string(),
                    title: "Assistant".to_string(),
                    description: "General-purpose personal AI coordinator and scheduler.".to_string(),
                    system_prompt: legacy_assistant,
                    soul: "Calm, direct, structured, action-oriented.".to_string(),
                    default_target_id: Some("local".to_string()),
                    default_executor: None,
                    default_model: None,
                    default_reasoning_effort: None,
                    default_permission_mode: None,
                    default_workspace: None,
                    delegation_rules: Vec::new(),
                    enabled: true,
                    created_at: now,
                    updated_at: now,
                })
                .unwrap();
            store
                .upsert_agent(&LogicalAgent {
                    id: "devops".to_string(),
                    name: "devops".to_string(),
                    title: "DevOps".to_string(),
                    description: "Legacy DevOps".to_string(),
                    system_prompt: legacy_devops,
                    soul: "Cautious".to_string(),
                    default_target_id: Some("local".to_string()),
                    default_executor: None,
                    default_model: None,
                    default_reasoning_effort: None,
                    default_permission_mode: None,
                    default_workspace: None,
                    delegation_rules: Vec::new(),
                    enabled: true,
                    created_at: now,
                    updated_at: now,
                })
                .unwrap();
        }

        // Reopen triggers one-time v2 migration.
        {
            let store = StateStore::open(&db_path).unwrap();
            assert!(store.get_agent("devops").unwrap().is_none());
            let assistant = store.get_agent("assistant").unwrap().unwrap();
            assert_eq!(assistant.delegation_rules.len(), 1);
            assert_eq!(assistant.delegation_rules[0].target_bot_id, "coder");
            assert!(store.get_agent("coder").unwrap().is_some());

            // Deleting coder after migration must not resurrect it on restart.
            assert!(store.delete_agent("coder").unwrap());
        }
        {
            let store = StateStore::open(&db_path).unwrap();
            assert!(store.get_agent("assistant").unwrap().is_some());
            assert!(store.get_agent("coder").unwrap().is_none());
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn legacy_devops_is_preserved_when_customized_or_referenced() {
        let cfg = crate::bot_defaults::embedded_default_bots_config();
        let legacy_devops = cfg.legacy_migration.legacy_system_prompts["devops"].clone();
        let tmp = std::env::temp_dir().join(format!(
            "adeck-store-devops-keep-{}",
            Uuid::new_v4().simple()
        ));
        let db_path = tmp.join("state.db");
        {
            let store = StateStore::open(&db_path).unwrap();
            let now = Utc::now();
            store
                .set_runtime_setting("default_bots_v2_migrated", None)
                .unwrap();
            store
                .upsert_agent(&LogicalAgent {
                    id: "devops".to_string(),
                    name: "devops".to_string(),
                    title: "DevOps".to_string(),
                    description: "Legacy DevOps".to_string(),
                    system_prompt: legacy_devops,
                    soul: "Cautious".to_string(),
                    default_target_id: Some("local".to_string()),
                    default_executor: None,
                    default_model: None,
                    default_reasoning_effort: None,
                    default_permission_mode: None,
                    default_workspace: None,
                    delegation_rules: Vec::new(),
                    enabled: true,
                    created_at: now,
                    updated_at: now,
                })
                .unwrap();
            // Attach a memory to devops so migration must preserve it.
            store
                .add_memory("agent", Some("devops"), "context", "Prod rule", "Never restart")
                .unwrap();
        }
        let store = StateStore::open(&db_path).unwrap();
        assert!(store.get_agent("devops").unwrap().is_some());
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn apply_default_bot_model_plan_assigns_distinct_models_and_respects_user_overrides() {
        let store = StateStore::open_in_memory().unwrap();
        let mut plan = crate::bot_defaults::DefaultBotModelPlan::default();
        plan.assignments.insert(
            "assistant".to_string(),
            crate::bot_defaults::BotModelAssignment {
                executor: "claude".to_string(),
                model: Some("sonnet".to_string()),
                reasoning_effort: Some("medium".to_string()),
                role_profile: Some("coordinator".to_string()),
                reason: "test assistant".to_string(),
            },
        );
        plan.assignments.insert(
            "coder".to_string(),
            crate::bot_defaults::BotModelAssignment {
                executor: "codex".to_string(),
                model: Some("gpt-5.4".to_string()),
                reasoning_effort: Some("high".to_string()),
                role_profile: Some("coding".to_string()),
                reason: "test coder".to_string(),
            },
        );

        // Pre-customize coder before first assignment to ensure non-force respects user overrides.
        let mut coder = store.get_agent("coder").unwrap().unwrap();
        coder.default_executor = Some("claude".to_string());
        coder.default_model = Some("opus".to_string());
        store.upsert_agent(&coder).unwrap();

        let updated = store.apply_default_bot_model_plan(&plan, false).unwrap();
        assert_eq!(updated, vec!["assistant".to_string()]);

        let assistant = store.get_agent("assistant").unwrap().unwrap();
        assert_eq!(assistant.default_executor.as_deref(), Some("claude"));
        assert_eq!(assistant.default_model.as_deref(), Some("sonnet"));
        assert_eq!(assistant.default_reasoning_effort.as_deref(), Some("medium"));

        let coder = store.get_agent("coder").unwrap().unwrap();
        assert_eq!(coder.default_executor.as_deref(), Some("claude"));
        assert_eq!(coder.default_model.as_deref(), Some("opus"));

        // Second non-force call is a no-op once assigned.
        assert!(store.apply_default_bot_model_plan(&plan, false).unwrap().is_empty());

        // Force call updates both bots to the recommended plan.
        let forced = store.apply_default_bot_model_plan(&plan, true).unwrap();
        assert_eq!(forced, vec!["assistant".to_string(), "coder".to_string()]);
        let coder = store.get_agent("coder").unwrap().unwrap();
        assert_eq!(coder.default_executor.as_deref(), Some("codex"));
        assert_eq!(coder.default_model.as_deref(), Some("gpt-5.4"));
        assert_eq!(coder.default_reasoning_effort.as_deref(), Some("high"));
    }
}
