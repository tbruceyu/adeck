use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Context, Result, bail};
use adeck_daemon_core::{StateStore, Target, TargetKind, TargetStatus};
use tokio::process::Command;
use tokio::sync::watch;
use tracing::{info, warn};

use crate::events::EventBus;

const RECONNECT_BACKOFF_SECS: [u64; 5] = [5, 15, 45, 120, 300];
const MAX_RECONNECT_ATTEMPTS: usize = 10;

#[derive(Debug, Clone)]
pub struct CommandOutput {
    pub stdout: String,
    pub stderr: String,
    pub exit_code: i32,
}

impl CommandOutput {
    pub fn ok(&self) -> bool {
        self.exit_code == 0
    }
}

struct TunnelHandle {
    stop_tx: watch::Sender<bool>,
    remote_socket_path: String,
}

/// Manages OpenSSH ControlMaster sockets, short-lived remote commands, and
/// persistent `-R <remote_uds>:<local_uds>` reverse tunnels with automatic
/// stale-socket cleanup and exponential backoff reconnects.
pub struct SshManager {
    store: Arc<StateStore>,
    events: EventBus,
    local_hook_socket: PathBuf,
    tunnels: Mutex<HashMap<String, TunnelHandle>>,
    control_sockets: Mutex<HashMap<String, PathBuf>>,
}

impl SshManager {
    pub fn new(
        store: Arc<StateStore>,
        events: EventBus,
        local_hook_socket: PathBuf,
    ) -> Self {
        Self {
            store,
            events,
            local_hook_socket,
            tunnels: Mutex::new(HashMap::new()),
            control_sockets: Mutex::new(HashMap::new()),
        }
    }

    pub fn local_hook_socket(&self) -> &Path {
        &self.local_hook_socket
    }

    /// Compute a short, collision-free per-user remote Unix socket path.
    pub fn remote_socket_path_for(target: &Target, uid: Option<u32>) -> String {
        let uid_str = uid
            .map(|u| u.to_string())
            .unwrap_or_else(|| "0".to_string());
        let short = short_hash(&target.id);
        format!("/tmp/sa-hook-{uid_str}-{short}.sock")
    }

    /// Short local ControlMaster path safely under macOS's 104-byte `sun_path` limit.
    pub fn control_socket_path_for(&self, target: &Target) -> PathBuf {
        let mut map = self.control_sockets.lock().unwrap();
        if let Some(existing) = map.get(&target.id) {
            return existing.clone();
        }
        let short = short_hash(&target.id);
        let dir = PathBuf::from(format!("/tmp/sa-ctl-{short}"));
        let _ = std::fs::create_dir_all(&dir);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));
        }
        let sock = dir.join("c.sock");
        map.insert(target.id.clone(), sock.clone());
        sock
    }

    /// Build base OpenSSH flags honoring `~/.ssh/config`, `ProxyJump`, port,
    /// identity file, and optional ControlMaster reuse.
    pub fn base_ssh_args(target: &Target, control_path: Option<&Path>) -> Vec<String> {
        let mut args = vec![
            "-o".to_string(),
            "BatchMode=yes".to_string(),
            "-o".to_string(),
            "ConnectTimeout=10".to_string(),
            "-o".to_string(),
            "ServerAliveInterval=15".to_string(),
            "-o".to_string(),
            "ServerAliveCountMax=2".to_string(),
        ];
        if let Some(cp) = control_path {
            args.extend([
                "-o".to_string(),
                "ControlMaster=auto".to_string(),
                "-o".to_string(),
                format!("ControlPath={}", cp.display()),
                "-o".to_string(),
                "ControlPersist=120".to_string(),
            ]);
        } else {
            args.extend([
                "-o".to_string(),
                "ControlMaster=no".to_string(),
                "-o".to_string(),
                "ControlPath=none".to_string(),
            ]);
        }
        if let Some(port) = target.port {
            args.push("-p".to_string());
            args.push(port.to_string());
        }
        if let Some(identity) = target
            .identity_file
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            args.push("-i".to_string());
            args.push(expand_tilde(identity));
        }
        args
    }

    /// Execute a command on `target` (locally via `/bin/sh -c` or remotely via OpenSSH).
    pub async fn run_command(
        &self,
        target: &Target,
        command: &str,
        timeout: Duration,
    ) -> Result<CommandOutput> {
        let mut cmd = if target.kind == TargetKind::Local {
            let mut c = Command::new("/bin/sh");
            c.arg("-c").arg(command);
            c
        } else {
            let dest = target.ssh_destination();
            if dest.is_empty() {
                bail!("SSH target '{}' has an empty host", target.name);
            }
            let cp = self.control_socket_path_for(target);
            let mut c = Command::new("/usr/bin/ssh");
            c.args(Self::base_ssh_args(target, Some(&cp)));
            c.arg(dest);
            c.arg(command);
            apply_ssh_env(&mut c, target);
            c
        };

        cmd.stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);

        let output = tokio::time::timeout(timeout, cmd.output())
            .await
            .with_context(|| format!("command timed out after {}s on target '{}'", timeout.as_secs(), target.name))?
            .with_context(|| format!("failed to spawn command on target '{}'", target.name))?;

        Ok(CommandOutput {
            stdout: String::from_utf8_lossy(&output.stdout).to_string(),
            stderr: String::from_utf8_lossy(&output.stderr).to_string(),
            exit_code: output.status.code().unwrap_or(-1),
        })
    }

    /// Start (or restart) a persistent `-R <remote_sock>:<local_hook_sock>` reverse
    /// Unix socket tunnel for an SSH target with exponential backoff reconnect.
    pub async fn connect_tunnel(self: &Arc<Self>, target: &Target) -> Result<String> {
        if target.kind == TargetKind::Local {
            return Ok(self.local_hook_socket.to_string_lossy().to_string());
        }

        // Probe remote UID if not yet known so the remote socket is per-user.
        let uid = match target.capabilities.uid {
            Some(u) => Some(u),
            None => self
                .run_command(target, "id -u", Duration::from_secs(8))
                .await
                .ok()
                .filter(|o| o.ok())
                .and_then(|o| o.stdout.trim().parse::<u32>().ok()),
        };
        let remote_sock = target
            .remote_socket_path
            .clone()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| Self::remote_socket_path_for(target, uid));

        self.disconnect_tunnel(&target.id);

        let (stop_tx, mut stop_rx) = watch::channel(false);
        {
            let mut map = self.tunnels.lock().unwrap();
            map.insert(
                target.id.clone(),
                TunnelHandle {
                    stop_tx,
                    remote_socket_path: remote_sock.clone(),
                },
            );
        }

        let _ = self.store.update_target_status(
            &target.id,
            TargetStatus::Connecting,
            None,
            Some(&remote_sock),
        );
        let _ = self.events.emit(
            "target.connecting",
            None,
            None,
            Some(&target.id),
            serde_json::json!({ "target_id": target.id, "remote_socket": remote_sock }),
        );

        let mgr = Arc::clone(self);
        let target_owned = target.clone();
        let remote_sock_owned = remote_sock.clone();

        tokio::spawn(async move {
            let mut attempt = 0usize;
            loop {
                if *stop_rx.borrow() {
                    break;
                }
                // Clear stale remote socket before -R bind (macOS LibreSSL ssh ignores
                // StreamLocalBindUnlink=yes for -R Unix sockets).
                let rm_cmd = format!("rm -f -- {}", shell_quote(&remote_sock_owned));
                let _ = mgr
                    .run_command(&target_owned, &rm_cmd, Duration::from_secs(6))
                    .await;

                if *stop_rx.borrow() {
                    break;
                }

                let mut cmd = Command::new("/usr/bin/ssh");
                cmd.args([
                    "-N",
                    "-T",
                    "-o",
                    "BatchMode=yes",
                    "-o",
                    "ExitOnForwardFailure=yes",
                    "-o",
                    "ServerAliveInterval=15",
                    "-o",
                    "ServerAliveCountMax=2",
                    "-o",
                    "StreamLocalBindUnlink=yes",
                    "-o",
                    "StreamLocalBindMask=0077",
                    "-o",
                    "ControlMaster=no",
                    "-o",
                    "ControlPath=none",
                ]);
                if let Some(port) = target_owned.port {
                    cmd.args(["-p", &port.to_string()]);
                }
                if let Some(identity) = target_owned
                    .identity_file
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    cmd.args(["-i", &expand_tilde(identity)]);
                }
                cmd.args([
                    "-R",
                    &format!(
                        "{}:{}",
                        remote_sock_owned,
                        mgr.local_hook_socket.display()
                    ),
                    &target_owned.ssh_destination(),
                ]);
                apply_ssh_env(&mut cmd, &target_owned);
                cmd.stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::piped())
                    .kill_on_drop(true);

                match cmd.spawn() {
                    Ok(mut child) => {
                        let started = tokio::time::Instant::now();
                        // If tunnel stays up for 500ms, mark connected.
                        let connected_timer = tokio::time::sleep(Duration::from_millis(500));
                        tokio::pin!(connected_timer);
                        let mut marked_connected = false;

                        let exit_status = loop {
                            tokio::select! {
                                _ = stop_rx.changed() => {
                                    if *stop_rx.borrow() {
                                        let _ = child.kill().await;
                                        let _ = mgr.store.update_target_status(&target_owned.id, TargetStatus::Disconnected, None, None);
                                        let _ = mgr.events.emit("target.disconnected", None, None, Some(&target_owned.id), serde_json::json!({"target_id": target_owned.id}));
                                        return;
                                    }
                                }
                                _ = &mut connected_timer, if !marked_connected => {
                                    marked_connected = true;
                                    attempt = 0;
                                    info!(target_id = %target_owned.id, remote_sock = %remote_sock_owned, "SSH reverse tunnel connected");
                                    let _ = mgr.store.update_target_status(&target_owned.id, TargetStatus::Connected, None, Some(&remote_sock_owned));
                                    let _ = mgr.events.emit("target.connected", None, None, Some(&target_owned.id), serde_json::json!({"target_id": target_owned.id, "remote_socket": remote_sock_owned}));
                                }
                                res = child.wait() => {
                                    break res;
                                }
                            }
                        };

                        let err_msg = match exit_status {
                            Ok(st) => format!("ssh tunnel exited with code {:?}", st.code()),
                            Err(e) => format!("ssh tunnel wait error: {e}"),
                        };
                        if started.elapsed() > Duration::from_secs(30) {
                            attempt = 0;
                        }
                        warn!(target_id = %target_owned.id, error = %err_msg, "SSH reverse tunnel dropped");
                        let _ = mgr.store.update_target_status(
                            &target_owned.id,
                            TargetStatus::Failed,
                            Some(&err_msg),
                            None,
                        );
                        let _ = mgr.events.emit(
                            "target.disconnected",
                            None,
                            None,
                            Some(&target_owned.id),
                            serde_json::json!({"target_id": target_owned.id, "error": err_msg}),
                        );
                    }
                    Err(e) => {
                        let err_msg = format!("failed to spawn ssh tunnel: {e}");
                        let _ = mgr.store.update_target_status(
                            &target_owned.id,
                            TargetStatus::Failed,
                            Some(&err_msg),
                            None,
                        );
                    }
                }

                if !target_owned.auto_connect {
                    break;
                }
                attempt += 1;
                if attempt > MAX_RECONNECT_ATTEMPTS {
                    warn!(target_id = %target_owned.id, "exhausted SSH tunnel reconnect attempts");
                    break;
                }
                let delay = reconnect_delay(attempt);
                tokio::select! {
                    _ = stop_rx.changed() => {
                        if *stop_rx.borrow() {
                            break;
                        }
                    }
                    _ = tokio::time::sleep(Duration::from_secs(delay)) => {}
                }
            }
        });

        Ok(remote_sock)
    }

    pub fn disconnect_tunnel(&self, target_id: &str) {
        if let Some(handle) = self.tunnels.lock().unwrap().remove(target_id) {
            let _ = handle.stop_tx.send(true);
            let _ = self
                .store
                .update_target_status(target_id, TargetStatus::Disconnected, None, None);
        }
    }

    pub fn active_remote_socket(&self, target_id: &str) -> Option<String> {
        self.tunnels
            .lock()
            .unwrap()
            .get(target_id)
            .map(|h| h.remote_socket_path.clone())
    }

    pub fn shutdown_all(&self) {
        let mut map = self.tunnels.lock().unwrap();
        for (_, handle) in map.drain() {
            let _ = handle.stop_tx.send(true);
        }
        let mut ctls = self.control_sockets.lock().unwrap();
        for (_, path) in ctls.drain() {
            let _ = std::fs::remove_file(&path);
            if let Some(parent) = path.parent() {
                let _ = std::fs::remove_dir(parent);
            }
        }
    }
}

pub fn reconnect_delay(attempt: usize) -> u64 {
    let idx = attempt.saturating_sub(1).min(RECONNECT_BACKOFF_SECS.len() - 1);
    RECONNECT_BACKOFF_SECS[idx]
}

pub fn shell_quote(raw: &str) -> String {
    format!("'{}'", raw.replace('\'', "'\\''"))
}

fn expand_tilde(path: &str) -> String {
    if let Some(rest) = path.strip_prefix("~/")
        && let Ok(home) = std::env::var("HOME")
    {
        return format!("{home}/{rest}");
    }
    path.to_string()
}

fn apply_ssh_env(cmd: &mut Command, target: &Target) {
    if let Some(auth) = target
        .auth_socket
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        cmd.env("SSH_AUTH_SOCK", expand_tilde(auth));
    }
}

fn short_hash(input: &str) -> String {
    use adeck_daemon_core::session_home_digest;
    session_home_digest(input)[..8].to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reconnect_backoff_schedule_clamps() {
        assert_eq!(reconnect_delay(1), 5);
        assert_eq!(reconnect_delay(2), 15);
        assert_eq!(reconnect_delay(3), 45);
        assert_eq!(reconnect_delay(5), 300);
        assert_eq!(reconnect_delay(99), 300);
    }

    #[test]
    fn shell_quote_escapes_single_quotes() {
        assert_eq!(shell_quote("a'b"), "'a'\\''b'");
    }
}
