//! Canonical cross-platform AdeckDaemon path resolution and live loopback
//! endpoint (`http.endpoint`) discovery.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};

/// Loopback TCP/IP endpoint discovered from `<adeck-daemon-data-dir>/http.endpoint`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdeckDaemonEndpoint {
    pub url: String,
    pub host: String,
    pub port: u16,
    pub token: String,
    pub pid: i32,
    pub data_dir: String,
}

impl AdeckDaemonEndpoint {
    pub fn is_loopback(&self) -> bool {
        let lower = self.host.to_ascii_lowercase();
        lower == "127.0.0.1" || lower == "::1" || lower == "localhost"
    }

    pub fn is_process_alive(&self) -> bool {
        is_pid_alive(self.pid)
    }

    /// Reads and validates a live loopback TCP endpoint from disk.
    /// Rejects non-loopback hosts, dead PIDs, empty tokens, or mismatched data dirs.
    pub fn load_live(
        endpoint_file: &Path,
        expected_data_dir: Option<&Path>,
    ) -> Option<Self> {
        let raw = fs::read(endpoint_file).ok()?;
        let endpoint: Self = serde_json::from_slice(&raw).ok()?;
        if !endpoint.is_loopback()
            || endpoint.port == 0
            || endpoint.token.is_empty()
            || !endpoint.is_process_alive()
        {
            return None;
        }
        if let Some(expected) = expected_data_dir {
            let expected_str = expected.to_string_lossy();
            if !expected_str.is_empty()
                && normalize_path_for_compare(expected)
                    != normalize_path_for_compare(Path::new(&endpoint.data_dir))
            {
                return None;
            }
        }
        Some(endpoint)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdeckDaemonPaths {
    pub data_dir: String,
    pub control_socket: String,
    pub hook_socket: String,
    pub bot_root: String,
    pub log_file: String,
    pub http_endpoint_file: String,
    pub http_bind_addr: String,
}

/// Resolves all canonical AdeckDaemon paths for the current user and build flavor.
pub fn resolve_daemon_paths(
    home_dir: &str,
    is_debug: bool,
    uid: u32,
    env: &HashMap<String, String>,
) -> AdeckDaemonPaths {
    let data_dir = env
        .get("ADECK_DAEMON_DATA_DIR")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .map(|s| expand_tilde_with_home(s, home_dir))
        .unwrap_or_else(|| {
            let dir_name = if is_debug { "daemon-debug" } else { "daemon" };
            format!("{home_dir}/.adeck/{dir_name}")
        });

    let control_socket = env
        .get("ADECK_DAEMON_CONTROL_SOCKET")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .map(|s| expand_tilde_with_home(s, home_dir))
        .unwrap_or_else(|| format!("{data_dir}/control.sock"));

    let hook_socket = env
        .get("ADECK_DAEMON_HOOK_SOCKET_PATH")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .map(|s| expand_tilde_with_home(s, home_dir))
        .unwrap_or_else(|| {
            let suffix = if is_debug { "-debug" } else { "" };
            format!("/tmp/adeck-daemon-hook-{uid}{suffix}.sock")
        });

    let http_bind_addr = env
        .get("ADECK_DAEMON_HTTP_BIND")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| "127.0.0.1:0".to_string());

    AdeckDaemonPaths {
        bot_root: format!("{data_dir}/bot"),
        log_file: format!("{data_dir}/logs/daemon.log"),
        http_endpoint_file: format!("{data_dir}/http.endpoint"),
        data_dir,
        control_socket,
        hook_socket,
        http_bind_addr,
    }
}

fn expand_tilde_with_home(path: &str, home_dir: &str) -> String {
    if path == "~" {
        return home_dir.to_string();
    }
    if let Some(rest) = path.strip_prefix("~/") {
        return format!("{home_dir}/{rest}");
    }
    path.to_string()
}

fn normalize_path_for_compare(path: &Path) -> PathBuf {
    if let Ok(canon) = fs::canonicalize(path) {
        return canon;
    }
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            std::path::Component::CurDir => {}
            std::path::Component::ParentDir => {
                out.pop();
            }
            other => out.push(other),
        }
    }
    out
}

#[cfg(unix)]
pub fn is_pid_alive(pid: i32) -> bool {
    if pid <= 0 {
        return false;
    }
    unsafe { libc::kill(pid as libc::pid_t, 0) == 0 }
}

#[cfg(not(unix))]
pub fn is_pid_alive(pid: i32) -> bool {
    pid > 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_release_debug_and_env_overrides() {
        let empty = HashMap::new();
        let rel = resolve_daemon_paths("/Users/dev", false, 501, &empty);
        assert_eq!(rel.data_dir, "/Users/dev/.adeck/daemon");
        assert_eq!(rel.control_socket, "/Users/dev/.adeck/daemon/control.sock");
        assert_eq!(rel.http_endpoint_file, "/Users/dev/.adeck/daemon/http.endpoint");
        assert_eq!(rel.hook_socket, "/tmp/adeck-daemon-hook-501.sock");
        assert_eq!(rel.http_bind_addr, "127.0.0.1:0");

        let dbg = resolve_daemon_paths("/Users/dev", true, 501, &empty);
        assert_eq!(dbg.data_dir, "/Users/dev/.adeck/daemon-debug");
        assert_eq!(dbg.hook_socket, "/tmp/adeck-daemon-hook-501-debug.sock");

        let mut overrides = HashMap::new();
        overrides.insert("ADECK_DAEMON_DATA_DIR".to_string(), "~/custom-d".to_string());
        let custom = resolve_daemon_paths("/Users/dev", false, 501, &overrides);
        assert_eq!(custom.data_dir, "/Users/dev/custom-d");
        assert_eq!(custom.http_endpoint_file, "/Users/dev/custom-d/http.endpoint");
    }

    #[test]
    fn loads_valid_live_endpoint_and_rejects_non_loopback_or_wrong_dir() {
        let root = std::env::temp_dir().join(format!("adeck-ep-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let ep_file = root.join("http.endpoint");

        let valid = AdeckDaemonEndpoint {
            url: "http://127.0.0.1:43210".to_string(),
            host: "127.0.0.1".to_string(),
            port: 43210,
            token: "secret-token".to_string(),
            pid: std::process::id() as i32,
            data_dir: root.to_string_lossy().to_string(),
        };
        fs::write(&ep_file, serde_json::to_vec(&valid).unwrap()).unwrap();

        assert_eq!(
            AdeckDaemonEndpoint::load_live(&ep_file, Some(&root)),
            Some(valid.clone())
        );
        assert_eq!(
            AdeckDaemonEndpoint::load_live(&ep_file, Some(Path::new("/tmp/other-dir"))),
            None
        );

        let remote = AdeckDaemonEndpoint {
            host: "198.51.100.10".to_string(),
            ..valid
        };
        fs::write(&ep_file, serde_json::to_vec(&remote).unwrap()).unwrap();
        assert_eq!(AdeckDaemonEndpoint::load_live(&ep_file, Some(&root)), None);

        let _ = fs::remove_dir_all(&root);
    }
}
