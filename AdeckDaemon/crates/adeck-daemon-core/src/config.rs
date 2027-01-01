use std::path::{Path, PathBuf};

/// Global permission handling policy for incoming CLI PermissionRequest hooks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PermissionPolicy {
    /// Block and wait for explicit human/Coordinator resolution via Attention Gate.
    Ask,
    /// Auto-allow safe read-only tools (Read, Glob, Grep, LS, WebSearch); ask for mutations/exec.
    AutoAllowRead,
    /// Auto-allow all permission requests (for trusted sandboxed automation).
    AutoAllowAll,
}

impl PermissionPolicy {
    pub fn from_str_lossy(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "auto_allow_read" | "autoallowread" | "read" => Self::AutoAllowRead,
            "auto_allow_all" | "autoallowall" | "all" | "autonomous" => Self::AutoAllowAll,
            _ => Self::Ask,
        }
    }

    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Ask => "ask",
            Self::AutoAllowRead => "auto_allow_read",
            Self::AutoAllowAll => "auto_allow_all",
        }
    }
}

/// Runtime directory and server endpoint configuration for AdeckDaemon.
#[derive(Debug, Clone)]
pub struct EngineConfig {
    pub data_dir: PathBuf,
    /// Optional TCP HTTP bind address (disabled by default; local traffic uses `control.sock`).
    pub http_bind: Option<String>,
    pub control_socket_path: PathBuf,
    pub hook_socket_path: PathBuf,
    pub runtime_home_ttl_days: u64,
    pub default_coordinator_cli: String,
    pub permission_policy: PermissionPolicy,
}

impl EngineConfig {
    /// Resolve default configuration under `~/.adeck/daemon` (or `ADECK_DAEMON_DATA_DIR`).
    pub fn from_env() -> Self {
        let data_dir = std::env::var("ADECK_DAEMON_DATA_DIR")
            .ok()
            .filter(|v| !v.trim().is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(default_data_dir);

        let http_bind = std::env::var("ADECK_DAEMON_HTTP_BIND")
            .ok()
            .map(|v| v.trim().to_string())
            .filter(|v| !v.is_empty());

        let default_coordinator_cli = std::env::var("ADECK_DAEMON_COORDINATOR_CLI")
            .ok()
            .filter(|v| !v.trim().is_empty())
            .unwrap_or_else(|| "claude".to_string());

        let mut cfg = Self::with_data_dir(data_dir, http_bind, default_coordinator_cli);
        if let Ok(raw) = std::env::var("ADECK_DAEMON_PERMISSION_POLICY")
            && !raw.trim().is_empty()
        {
            cfg.permission_policy = PermissionPolicy::from_str_lossy(&raw);
        }
        cfg
    }

    pub fn with_data_dir(
        data_dir: PathBuf,
        http_bind: Option<String>,
        default_coordinator_cli: String,
    ) -> Self {
        let control_socket_path = std::env::var("ADECK_DAEMON_CONTROL_SOCKET")
            .ok()
            .filter(|v| !v.trim().is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| data_dir.join("control.sock"));
        // Keep the hook socket path short under /tmp to stay safely below macOS's
        // 104-byte sockaddr_un.sun_path limit when forwarded by OpenSSH.
        let uid = current_uid_string();
        let hook_socket_path = std::env::var("ADECK_DAEMON_HOOK_SOCKET_PATH")
            .ok()
            .filter(|v| !v.trim().is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(format!("/tmp/adeck-daemon-hook-{uid}.sock")));

        Self {
            data_dir,
            http_bind: http_bind.filter(|v| !v.trim().is_empty()),
            control_socket_path,
            hook_socket_path,
            runtime_home_ttl_days: 7,
            default_coordinator_cli,
            permission_policy: PermissionPolicy::Ask,
        }
    }

    pub fn db_path(&self) -> PathBuf {
        self.data_dir.join("state.db")
    }

    /// Exclusive single-instance advisory lock file (`flock`) held for the
    /// lifetime of `adeck-daemon serve` for this `data_dir`.
    pub fn lock_file_path(&self) -> PathBuf {
        self.data_dir.join("adeck-daemon.lock")
    }

    /// Rebuildable Cache directory for debug event logs and disposable caches.
    ///
    /// - Honors `ADECK_DAEMON_CACHE_DIR` when explicitly configured.
    /// - For standard `~/.adeck/<profile>` data directories (e.g. `~/.adeck/daemon`
    ///   or `~/.adeck/daemon-debug`), places caches under the platform cache root
    ///   (`~/Library/Caches/dev.adeck.mac/<profile>` on macOS,
    ///   `$XDG_CACHE_HOME/adeck/<profile>` or `~/.cache/adeck/<profile>` elsewhere)
    ///   so system cache cleaners and Adeck Disk Cleanup can reclaim space freely.
    /// - For isolated/temporary `data_dir` paths (such as tests and sandboxes),
    ///   stores caches under `<data_dir>/cache` so runs stay self-contained.
    pub fn cache_dir(&self) -> PathBuf {
        if let Ok(raw) = std::env::var("ADECK_DAEMON_CACHE_DIR") {
            let trimmed = raw.trim();
            if !trimmed.is_empty() {
                return PathBuf::from(trimmed);
            }
        }
        if let Ok(home) = std::env::var("HOME")
            && !home.trim().is_empty()
        {
            let home_path = PathBuf::from(home);
            let adeck_root = home_path.join(".adeck");
            if let Ok(rel) = self.data_dir.strip_prefix(&adeck_root)
                && rel.components().count() == 1
                && let Some(profile) = rel.file_name()
            {
                return platform_cache_root(&home_path).join(profile);
            }
        }
        self.data_dir.join("cache")
    }

    /// Directory holding the bounded rotating debug event log ring
    /// (`events.log`, `events.log.1`, `events.log.2`) inside Cache.
    pub fn events_cache_dir(&self) -> PathBuf {
        self.cache_dir().join("events")
    }

    pub fn logs_dir(&self) -> PathBuf {
        self.data_dir.join("logs")
    }

    pub fn log_file_path(&self) -> PathBuf {
        self.logs_dir().join("daemon.log")
    }

    /// Discovery file storing the live loopback TCP HTTP endpoint (`127.0.0.1:<port>`)
    /// and per-instance Bearer token (`0600` permissions) for same-host clients.
    pub fn http_endpoint_file_path(&self) -> PathBuf {
        self.data_dir.join("http.endpoint")
    }

    /// Effective TCP bind address for `adeck-daemon serve`.
    /// Defaults to `"127.0.0.1:0"` (ephemeral conflict-free loopback port) unless
    /// explicitly overridden via `ADECK_DAEMON_HTTP_BIND` or disabled via
    /// `ADECK_DAEMON_DISABLE_TCP=1`.
    pub fn effective_tcp_bind(&self) -> Option<String> {
        if let Some(ref explicit) = self.http_bind
            && !explicit.trim().is_empty()
        {
            return Some(explicit.trim().to_string());
        }
        if std::env::var("ADECK_DAEMON_DISABLE_TCP")
            .ok()
            .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        {
            return None;
        }
        Some("127.0.0.1:0".to_string())
    }

    /// Root directory for per-bot isolated session workspaces (`<data_dir>/bot`).
    pub fn bot_root_dir(&self) -> PathBuf {
        self.data_dir.join("bot")
    }

    pub fn default_workspace_dir(&self) -> PathBuf {
        self.bot_root_dir()
    }

    pub fn runtime_homes_dir(&self) -> PathBuf {
        self.data_dir.join("runtime-homes")
    }

    pub fn worktrees_dir(&self) -> PathBuf {
        self.data_dir.join("worktrees")
    }

    pub fn local_engine_scripts_dir(&self) -> PathBuf {
        self.data_dir.join("engine")
    }

    pub fn ensure_layout(&self) -> std::io::Result<()> {
        for dir in [
            self.data_dir.as_path(),
            self.logs_dir().as_path(),
            self.events_cache_dir().as_path(),
            self.bot_root_dir().as_path(),
            self.runtime_homes_dir().as_path(),
            self.worktrees_dir().as_path(),
            self.local_engine_scripts_dir().as_path(),
        ] {
            std::fs::create_dir_all(dir)?;
            restrict_dir_permissions(dir);
        }
        Ok(())
    }
}

fn platform_cache_root(home: &Path) -> PathBuf {
    #[cfg(target_os = "macos")]
    {
        home.join("Library").join("Caches").join("dev.adeck.mac")
    }
    #[cfg(not(target_os = "macos"))]
    {
        if let Ok(xdg) = std::env::var("XDG_CACHE_HOME") {
            let trimmed = xdg.trim();
            if !trimmed.is_empty() {
                return PathBuf::from(trimmed).join("adeck");
            }
        }
        home.join(".cache").join("adeck")
    }
}

fn default_data_dir() -> PathBuf {
    if let Ok(home) = std::env::var("HOME") {
        PathBuf::from(home).join(".adeck").join("daemon")
    } else {
        PathBuf::from("/tmp/.adeck/daemon")
    }
}

pub fn current_uid_string() -> String {
    #[cfg(unix)]
    {
        // Avoid adding libc dependency solely for getuid by checking env or id fallback.
        if let Ok(uid) = std::env::var("UID")
            && !uid.is_empty()
            && uid.chars().all(|c| c.is_ascii_digit())
        {
            return uid;
        }
        if let Ok(out) = std::process::Command::new("id").arg("-u").output()
            && out.status.success()
        {
            let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
            if !s.is_empty() && s.chars().all(|c| c.is_ascii_digit()) {
                return s;
            }
        }
    }
    "0".to_string()
}

pub fn restrict_dir_permissions(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700));
    }
    #[cfg(not(unix))]
    let _ = path;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn isolated_data_dir_places_events_cache_under_data_dir_cache() {
        let tmp = PathBuf::from("/tmp/adeck-config-test-isolated");
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        assert_eq!(cfg.lock_file_path(), tmp.join("adeck-daemon.lock"));
        if std::env::var("ADECK_DAEMON_CACHE_DIR")
            .ok()
            .filter(|v| !v.trim().is_empty())
            .is_none()
        {
            assert_eq!(cfg.cache_dir(), tmp.join("cache"));
            assert_eq!(cfg.events_cache_dir(), tmp.join("cache").join("events"));
        }
    }

    #[test]
    fn standard_home_adeck_profile_uses_platform_cache_root() {
        if std::env::var("ADECK_DAEMON_CACHE_DIR")
            .ok()
            .filter(|v| !v.trim().is_empty())
            .is_some()
        {
            return;
        }
        let Ok(home) = std::env::var("HOME") else {
            return;
        };
        let home_path = PathBuf::from(&home);
        let cfg = EngineConfig::with_data_dir(
            home_path.join(".adeck").join("daemon"),
            None,
            "claude".into(),
        );
        assert_eq!(
            cfg.events_cache_dir(),
            platform_cache_root(&home_path).join("daemon").join("events")
        );
    }
}
