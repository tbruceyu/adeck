use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde::{Deserialize, Serialize};
use adeck_daemon_core::{
    EngineConfig, StateStore, Target, TargetCapabilities, TargetKind, TurnContextDocument,
    session_home_digest,
};

use crate::ssh::{SshManager, shell_quote};

pub const REMOTE_HOOK_PY: &str = include_str!("../../../assets/remote/adeck-daemon-hook.py");
pub const REMOTE_WORKER_PY: &str = include_str!("../../../assets/remote/adeck-daemon-worker.py");
pub const REMOTE_INSTALLER_PY: &str = include_str!("../../../assets/remote/adeck-daemon-installer.py");
pub const REMOTE_OPENCODE_JS: &str = include_str!("../../../assets/remote/adeck-daemon-opencode.js");

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MaterializedRuntimeHome {
    pub runtime_home: String,
    pub state_dir: String,
    pub turn_context_file: String,
    #[serde(default)]
    pub projected: Vec<String>,
}

/// Handles local and SSH remote probe, kit deployment, host-wide global hook
/// install/uninstall, reverse-tunnel ping checks, and scoped per-session
/// runtime-home materialization with safe credential projection.
pub struct SshInjector {
    config: EngineConfig,
    store: Arc<StateStore>,
    ssh: Arc<SshManager>,
}

impl SshInjector {
    pub fn new(config: EngineConfig, store: Arc<StateStore>, ssh: Arc<SshManager>) -> Self {
        Self { config, store, ssh }
    }

    /// Materialize executable copies of the hook/worker/installer scripts locally.
    pub fn ensure_local_scripts(&self) -> Result<LocalScripts> {
        let dir = self.config.local_engine_scripts_dir();
        std::fs::create_dir_all(&dir)?;
        let hook = dir.join("adeck-daemon-hook.py");
        let worker = dir.join("adeck-daemon-worker.py");
        let installer = dir.join("adeck-daemon-installer.py");
        let opencode = dir.join("adeck-daemon-opencode.js");

        write_script(&hook, REMOTE_HOOK_PY, true)?;
        write_script(&worker, REMOTE_WORKER_PY, true)?;
        write_script(&installer, REMOTE_INSTALLER_PY, true)?;
        write_script(&opencode, REMOTE_OPENCODE_JS, false)?;

        Ok(LocalScripts {
            hook,
            worker,
            installer,
            opencode,
        })
    }

    /// Probe target capabilities (`uid`, `shell`, `tmux`, `git`, installed CLIs).
    pub async fn probe(&self, target: &Target) -> Result<TargetCapabilities> {
        let encoded = BASE64.encode(REMOTE_INSTALLER_PY.as_bytes());
        let cmd = format!(
            "\"${{SHELL:-/bin/sh}}\" -lc 'export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; printf %s {} | base64 -d | python3 - --mode probe'",
            encoded
        );
        let out = self
            .ssh
            .run_command(target, &cmd, Duration::from_secs(15))
            .await?;
        if !out.ok() {
            bail!("probe failed on '{}': {}", target.name, out.stderr.trim());
        }
        let caps: TargetCapabilities = serde_json::from_str(out.stdout.trim())
            .with_context(|| format!("invalid probe JSON from '{}': {}", target.name, out.stdout))?;
        self.store.update_target_capabilities(&target.id, &caps)?;
        Ok(caps)
    }

    /// End-to-end ping over the target's hook Unix socket (verifying SSH `-R`
    /// reverse tunnel roundtrip straight to our local `HookWorkerServer`).
    pub async fn test_tunnel(&self, target: &Target, socket_path: &str) -> Result<serde_json::Value> {
        self.upload_remote_kit(target).await?;
        let hook_path = if target.kind == TargetKind::Local {
            self.config
                .local_engine_scripts_dir()
                .join("adeck-daemon-hook.py")
                .to_string_lossy()
                .to_string()
        } else {
            "$HOME/.adeck/adeck-daemon/engine/adeck-daemon-hook.py".to_string()
        };
        let cmd = format!(
            "python3 {} --ping --socket {}",
            if target.kind == TargetKind::Local {
                shell_quote(&hook_path)
            } else {
                format!("\"{hook_path}\"")
            },
            shell_quote(socket_path)
        );
        let out = self
            .ssh
            .run_command(target, &cmd, Duration::from_secs(12))
            .await?;
        let parsed: serde_json::Value = serde_json::from_str(out.stdout.trim()).unwrap_or_else(|_| {
            serde_json::json!({
                "ok": out.ok(),
                "stdout": out.stdout.trim(),
                "stderr": out.stderr.trim(),
            })
        });
        if !out.ok() || parsed.get("ok").and_then(|v| v.as_bool()) != Some(true) {
            bail!("tunnel ping failed on '{}': {}", target.name, parsed);
        }
        Ok(parsed)
    }

    /// Idempotently upload the versioned remote kit (`~/.adeck/daemon/engine/*`).
    pub async fn upload_remote_kit(&self, target: &Target) -> Result<()> {
        if target.kind == TargetKind::Local {
            self.ensure_local_scripts()?;
            return Ok(());
        }
        let py = [
            "import base64, os, pathlib".to_string(),
            "d = pathlib.Path.home() / '.adeck' / 'adeck-daemon' / 'engine'".to_string(),
            "d.mkdir(parents=True, exist_ok=True)".to_string(),
            "files = {".to_string(),
            format!(
                "    'adeck-daemon-hook.py': ('''{}''', 0o755),",
                BASE64.encode(REMOTE_HOOK_PY.as_bytes())
            ),
            format!(
                "    'adeck-daemon-worker.py': ('''{}''', 0o755),",
                BASE64.encode(REMOTE_WORKER_PY.as_bytes())
            ),
            format!(
                "    'adeck-daemon-installer.py': ('''{}''', 0o755),",
                BASE64.encode(REMOTE_INSTALLER_PY.as_bytes())
            ),
            format!(
                "    'adeck-daemon-opencode.js': ('''{}''', 0o644),",
                BASE64.encode(REMOTE_OPENCODE_JS.as_bytes())
            ),
            "}".to_string(),
            "for name, (b64, mode) in files.items():".to_string(),
            "    p = d / name".to_string(),
            "    p.write_bytes(base64.b64decode(b64))".to_string(),
            "    os.chmod(p, mode)".to_string(),
            "print(str(d))".to_string(),
        ]
        .join("\n");
        let encoded = BASE64.encode(py.as_bytes());
        let cmd = format!("printf %s '{}' | base64 -d | python3", encoded);
        let out = self
            .ssh
            .run_command(target, &cmd, Duration::from_secs(25))
            .await?;
        if !out.ok() {
            bail!(
                "remote kit upload failed on '{}': {}",
                target.name,
                out.stderr.trim()
            );
        }
        Ok(())
    }

    /// Host-Wide injection: upload kit and idempotently patch 11+ CLI configs on
    /// `target` so even manually started CLI sessions report back over the tunnel.
    pub async fn install_global_hooks(
        &self,
        target: &Target,
        socket_path: &str,
    ) -> Result<serde_json::Value> {
        self.upload_remote_kit(target).await?;
        let hook_path = if target.kind == TargetKind::Local {
            self.config
                .local_engine_scripts_dir()
                .join("adeck-daemon-hook.py")
                .to_string_lossy()
                .to_string()
        } else {
            "$HOME/.adeck/adeck-daemon/engine/adeck-daemon-hook.py".to_string()
        };
        let opencode_path = if target.kind == TargetKind::Local {
            self.config
                .local_engine_scripts_dir()
                .join("adeck-daemon-opencode.js")
                .to_string_lossy()
                .to_string()
        } else {
            "$HOME/.adeck/adeck-daemon/engine/adeck-daemon-opencode.js".to_string()
        };
        let installer_path = if target.kind == TargetKind::Local {
            self.config
                .local_engine_scripts_dir()
                .join("adeck-daemon-installer.py")
                .to_string_lossy()
                .to_string()
        } else {
            "$HOME/.adeck/adeck-daemon/engine/adeck-daemon-installer.py".to_string()
        };

        let cmd = format!(
            "\"${{SHELL:-/bin/sh}}\" -lc \"export PATH=\\\"\\$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:\\$PATH\\\"; python3 {} --mode install-global --hook-path {} --opencode-plugin-path {} --socket-path {} --target-id {} --target-name {}\"",
            installer_path,
            hook_path,
            opencode_path,
            shell_quote(socket_path),
            shell_quote(&target.id),
            shell_quote(&target.name),
        );
        let out = self
            .ssh
            .run_command(target, &cmd, Duration::from_secs(30))
            .await?;
        if !out.ok() {
            bail!(
                "global hook install failed on '{}': {}",
                target.name,
                out.stderr.trim()
            );
        }
        let parsed: serde_json::Value =
            serde_json::from_str(out.stdout.trim()).unwrap_or_else(|_| {
                serde_json::json!({"ok": true, "raw": out.stdout.trim()})
            });
        let _ = self.probe(target).await;
        Ok(parsed)
    }

    /// Cleanly remove only AdeckDaemon-owned global hook entries on `target`.
    pub async fn uninstall_global_hooks(&self, target: &Target) -> Result<serde_json::Value> {
        let encoded = BASE64.encode(REMOTE_INSTALLER_PY.as_bytes());
        let cmd = format!(
            "\"${{SHELL:-/bin/sh}}\" -lc \"printf %s '{}' | base64 -d | python3 - --mode uninstall-global\"",
            encoded
        );
        let out = self
            .ssh
            .run_command(target, &cmd, Duration::from_secs(25))
            .await?;
        if !out.ok() {
            bail!(
                "global hook uninstall failed on '{}': {}",
                target.name,
                out.stderr.trim()
            );
        }
        let parsed: serde_json::Value =
            serde_json::from_str(out.stdout.trim()).unwrap_or(serde_json::json!({"ok": true}));
        let _ = self.probe(target).await;
        Ok(parsed)
    }

    /// Materialize an isolated per-(session, executor) RuntimeHome with safe
    /// credential projection (`.claude.json`, `auth.json`, `config.toml`, skills)
    /// and scoped AdeckDaemon hooks on EITHER Local or SSH targets.
    pub async fn materialize_runtime_home(
        &self,
        target: &Target,
        session_key: &str,
        executor: &str,
        turn_ctx: Option<&TurnContextDocument>,
    ) -> Result<MaterializedRuntimeHome> {
        self.upload_remote_kit(target).await?;
        let digest = session_home_digest(session_key);
        let ctx_b64 = match turn_ctx {
            Some(doc) => BASE64.encode(serde_json::to_vec_pretty(doc)?),
            None => String::new(),
        };

        let (installer_path, hook_path, root_dir) = if target.kind == TargetKind::Local {
            let scripts = self.ensure_local_scripts()?;
            (
                shell_quote(&scripts.installer.to_string_lossy()),
                shell_quote(&scripts.hook.to_string_lossy()),
                shell_quote(&self.config.runtime_homes_dir().to_string_lossy()),
            )
        } else {
            (
                "\"$HOME/.adeck/adeck-daemon/engine/adeck-daemon-installer.py\"".to_string(),
                "\"$HOME/.adeck/adeck-daemon/engine/adeck-daemon-hook.py\"".to_string(),
                "\"$HOME/.adeck/adeck-daemon/runtime-homes\"".to_string(),
            )
        };

        let cmd = format!(
            "python3 {installer} --mode materialize-home --root-dir {root} --digest {digest} --executor {exec} --hook-path {hook} --turn-ctx-b64 {ctx}",
            installer = installer_path,
            root = root_dir,
            digest = shell_quote(&digest),
            exec = shell_quote(executor),
            hook = hook_path,
            ctx = shell_quote(&ctx_b64),
        );

        let out = self
            .ssh
            .run_command(target, &cmd, Duration::from_secs(20))
            .await?;
        if !out.ok() {
            bail!(
                "materialize_runtime_home failed on '{}': {}",
                target.name,
                out.stderr.trim()
            );
        }
        let parsed: MaterializedRuntimeHome = serde_json::from_str(out.stdout.trim())
            .with_context(|| {
                format!(
                    "invalid materialize-home JSON from '{}': {}",
                    target.name, out.stdout
                )
            })?;
        Ok(parsed)
    }
}

#[derive(Debug, Clone)]
pub struct LocalScripts {
    pub hook: PathBuf,
    pub worker: PathBuf,
    pub installer: PathBuf,
    pub opencode: PathBuf,
}

fn write_script(path: &PathBuf, content: &str, executable: bool) -> std::io::Result<()> {
    std::fs::write(path, content.as_bytes())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = if executable { 0o755 } else { 0o644 };
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))?;
    }
    Ok(())
}
