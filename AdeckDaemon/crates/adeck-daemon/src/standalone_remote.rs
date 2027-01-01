//! Self-hosted Standalone remote credential storage and login helpers for
//! headless `adeck-daemon` hosts connecting to `adeck-gateway --standalone`.
//!
//! Credentials are persisted strictly inside `<data_dir>/standalone-remote.json`
//! with `0700` directory and `0600` file permissions via atomic temp-file
//! rename. Passwords and bearer tokens are never logged.

use std::io::{self, BufRead, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

use adeck_daemon_core::CloudSessionCredentials;
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use uuid::Uuid;

pub const CREDENTIALS_FILE_NAME: &str = "standalone-remote.json";

/// Parameters for logging into (and optionally registering on) a self-hosted
/// `adeck-gateway --standalone` server.
#[derive(Debug, Clone)]
pub struct StandaloneLoginParams {
    pub server_url: String,
    pub username: String,
    pub password: String,
    pub device_name: Option<String>,
    pub register_first: bool,
}

/// Returns the canonical credential file path under `data_dir`.
pub fn credentials_path(data_dir: &Path) -> PathBuf {
    data_dir.join(CREDENTIALS_FILE_NAME)
}

/// Validates and normalizes an HTTP(S) standalone gateway URL.
pub fn normalize_server_url(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("server URL must not be empty");
    }
    let parsed = reqwest::Url::parse(trimmed)
        .with_context(|| format!("invalid server URL '{trimmed}'"))?;
    match parsed.scheme() {
        "http" | "https" => {}
        other => bail!("unsupported server URL scheme '{other}' (expected http or https)"),
    }
    if parsed.host_str().unwrap_or("").is_empty() {
        bail!("server URL '{trimmed}' is missing a host");
    }
    Ok(trimmed.trim_end_matches('/').to_string())
}

/// Canonical host platform identifier accepted by `adeck-gateway`.
pub fn default_platform() -> &'static str {
    #[cfg(target_os = "macos")]
    {
        "macos"
    }
    #[cfg(target_os = "linux")]
    {
        "linux"
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        "daemon"
    }
}

/// Resolves a concise human-readable host name for `/api/auth/login` and
/// `/api/devices/register`.
pub fn default_device_name() -> String {
    if let Ok(name) = std::env::var("HOSTNAME") {
        let trimmed = name.trim();
        if !trimmed.is_empty() {
            return trimmed.chars().take(128).collect();
        }
    }
    #[cfg(unix)]
    {
        let mut buf = [0u8; 256];
        // SAFETY: `gethostname` writes a NUL-terminated string into `buf` up to `buf.len()`.
        let rc = unsafe { libc::gethostname(buf.as_mut_ptr().cast::<libc::c_char>(), buf.len()) };
        if rc == 0 {
            let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
            if let Ok(host) = std::str::from_utf8(&buf[..len]) {
                let trimmed = host.trim();
                if !trimmed.is_empty() {
                    return trimmed.chars().take(128).collect();
                }
            }
        }
    }
    "adeck-host".to_string()
}

/// Loads persisted standalone remote credentials if present and well-formed.
pub fn load_credentials(data_dir: &Path) -> Option<CloudSessionCredentials> {
    let path = credentials_path(data_dir);
    let raw = std::fs::read_to_string(&path).ok()?;
    let creds: CloudSessionCredentials = serde_json::from_str(&raw).ok()?;
    if creds.server_url.trim().is_empty() || creds.token.trim().is_empty() {
        return None;
    }
    Some(creds)
}

/// Persists standalone remote credentials atomically with `0700` dir / `0600` file permissions.
pub fn save_credentials(data_dir: &Path, creds: &CloudSessionCredentials) -> Result<()> {
    std::fs::create_dir_all(data_dir)
        .with_context(|| format!("failed to create data directory {}", data_dir.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(data_dir, std::fs::Permissions::from_mode(0o700));
    }

    let path = credentials_path(data_dir);
    let tmp = data_dir.join(format!("{CREDENTIALS_FILE_NAME}.tmp.{}", Uuid::new_v4()));
    let payload = serde_json::to_vec_pretty(creds)?;

    #[cfg(unix)]
    {
        use std::fs::OpenOptions;
        use std::os::unix::fs::OpenOptionsExt;
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&tmp)
            .with_context(|| format!("failed to create temp credential file {}", tmp.display()))?;
        file.write_all(&payload)?;
        file.sync_all()?;
    }
    #[cfg(not(unix))]
    {
        std::fs::write(&tmp, &payload)?;
    }

    std::fs::rename(&tmp, &path)
        .with_context(|| format!("failed to commit credential file {}", path.display()))?;
    Ok(())
}

/// Removes persisted standalone remote credentials if present. Returns `true`
/// when a file was deleted.
pub fn clear_credentials(data_dir: &Path) -> Result<bool> {
    let path = credentials_path(data_dir);
    match std::fs::remove_file(&path) {
        Ok(()) => Ok(true),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(err) => Err(err).with_context(|| format!("failed to remove {}", path.display())),
    }
}

/// Authenticates against a self-hosted `adeck-gateway --standalone` server and
/// persists the resulting bearer token and stable installation UUID.
pub async fn login_standalone(
    data_dir: &Path,
    params: StandaloneLoginParams,
) -> Result<CloudSessionCredentials> {
    let server_url = normalize_server_url(&params.server_url)?;
    let username = params.username.trim().to_string();
    if username.is_empty() {
        bail!("username must not be empty");
    }
    if params.password.is_empty() {
        bail!("password must not be empty");
    }

    let device_name = params
        .device_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.chars().take(128).collect::<String>())
        .unwrap_or_else(default_device_name);
    let platform = default_platform().to_string();

    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()?;

    if params.register_first {
        let reg_resp = client
            .post(format!("{server_url}/api/auth/register"))
            .json(&json!({
                "username": username,
                "password": params.password,
            }))
            .send()
            .await
            .with_context(|| format!("failed to reach {server_url}/api/auth/register"))?;
        if !reg_resp.status().is_success() {
            let status = reg_resp.status();
            let err_text = extract_api_error(reg_resp).await;
            bail!("standalone registration failed (HTTP {status}): {err_text}");
        }
    }

    let login_resp = client
        .post(format!("{server_url}/api/auth/login"))
        .json(&json!({
            "username": username,
            "password": params.password,
            "platform": platform,
            "device_name": device_name,
        }))
        .send()
        .await
        .with_context(|| format!("failed to reach {server_url}/api/auth/login"))?;
    if !login_resp.status().is_success() {
        let status = login_resp.status();
        let err_text = extract_api_error(login_resp).await;
        bail!("standalone login failed (HTTP {status}): {err_text}");
    }

    let body: Value = login_resp
        .json()
        .await
        .context("failed to parse standalone login response JSON")?;
    let data = body.get("data").unwrap_or(&body);
    let token = data["token"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .context("standalone login response missing data.token")?
        .to_string();
    let resolved_username = data["user"]["username"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&username)
        .to_string();
    let user_id = data["user"]["id"].as_str().map(ToString::to_string);
    let auth_session_id = data["auth_session_id"].as_str().map(ToString::to_string);

    // Preserve the machine's existing installation UUID across re-logins so
    // `adeck-gateway` updates the same host record instead of creating duplicates.
    let existing_installation_id = load_credentials(data_dir)
        .map(|existing| existing.resolved_installation_id())
        .unwrap_or_else(|| Uuid::new_v4().to_string());

    let creds = CloudSessionCredentials {
        server_url,
        username: resolved_username,
        user_id,
        auth_session_id,
        token,
        platform,
        device_id: existing_installation_id.clone(),
        installation_id: Some(existing_installation_id),
        device_name,
    };

    let data_dir_owned = data_dir.to_path_buf();
    let creds_to_save = creds.clone();
    tokio::task::spawn_blocking(move || save_credentials(&data_dir_owned, &creds_to_save))
        .await
        .context("credential save task panicked")??;

    Ok(creds)
}

async fn extract_api_error(resp: reqwest::Response) -> String {
    let text = resp.text().await.unwrap_or_default();
    if let Ok(json) = serde_json::from_str::<Value>(&text) {
        if let Some(code) = json["error"]["code"].as_str() {
            return code.to_string();
        }
        if let Some(msg) = json["error"].as_str() {
            return msg.to_string();
        }
    }
    let trimmed = text.trim();
    if trimmed.is_empty() {
        "request rejected".to_string()
    } else {
        trimmed.chars().take(240).collect()
    }
}

/// Reads a password from stdin, disabling terminal echo when attached to a Unix TTY.
pub fn read_password_prompt(prompt: &str) -> Result<String> {
    #[cfg(unix)]
    {
        let is_tty = unsafe { libc::isatty(libc::STDIN_FILENO) } == 1;
        if is_tty {
            eprint!("{prompt}");
            let _ = io::stderr().flush();

            let mut orig: libc::termios = unsafe { std::mem::zeroed() };
            let got_attrs = unsafe { libc::tcgetattr(libc::STDIN_FILENO, &mut orig) } == 0;
            struct TermiosGuard {
                active: bool,
                orig: libc::termios,
            }
            impl Drop for TermiosGuard {
                fn drop(&mut self) {
                    if self.active {
                        unsafe {
                            libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &self.orig);
                        }
                    }
                }
            }
            let _guard = TermiosGuard {
                active: got_attrs,
                orig,
            };
            if got_attrs {
                let mut no_echo = orig;
                no_echo.c_lflag &= !libc::ECHO;
                unsafe {
                    libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &no_echo);
                }
            }

            let mut line = String::new();
            io::stdin().lock().read_line(&mut line)?;
            eprintln!();
            return Ok(line.trim_end_matches(&['\r', '\n'][..]).to_string());
        }
    }

    let mut line = String::new();
    io::stdin().lock().read_line(&mut line)?;
    Ok(line.trim_end_matches(&['\r', '\n'][..]).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::routing::post;
    use axum::{Json, Router};

    #[test]
    fn normalize_server_url_validates_and_trims() {
        assert_eq!(
            normalize_server_url(" https://relay.example.com/ ").unwrap(),
            "https://relay.example.com"
        );
        assert_eq!(
            normalize_server_url("http://127.0.0.1:5101///").unwrap(),
            "http://127.0.0.1:5101"
        );
        assert!(normalize_server_url("").is_err());
        assert!(normalize_server_url("ftp://relay.example.com").is_err());
        assert!(normalize_server_url("relay.example.com").is_err());
    }

    #[test]
    fn credentials_roundtrip_and_permissions() {
        let dir = std::env::temp_dir().join(format!("adeck-standalone-test-{}", Uuid::new_v4()));
        let install_id = Uuid::new_v4().to_string();
        let creds = CloudSessionCredentials {
            server_url: "https://relay.example.com".into(),
            username: "alice".into(),
            user_id: Some("u-1".into()),
            auth_session_id: Some("s-1".into()),
            token: "secret-tok".into(),
            platform: "linux".into(),
            device_id: install_id.clone(),
            installation_id: Some(install_id),
            device_name: "linux-box".into(),
        };

        assert!(load_credentials(&dir).is_none());
        save_credentials(&dir, &creds).unwrap();
        let loaded = load_credentials(&dir).expect("should load saved credentials");
        assert_eq!(loaded, creds);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(credentials_path(&dir))
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }

        assert!(clear_credentials(&dir).unwrap());
        assert!(!clear_credentials(&dir).unwrap());
        assert!(load_credentials(&dir).is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn login_standalone_registers_logs_in_and_preserves_installation_uuid() {
        let app = Router::new()
            .route(
                "/api/auth/register",
                post(|Json(body): Json<Value>| async move {
                    Json(json!({
                        "data": {
                            "id": "user-42",
                            "username": body["username"]
                        }
                    }))
                }),
            )
            .route(
                "/api/auth/login",
                post(|Json(body): Json<Value>| async move {
                    Json(json!({
                        "data": {
                            "token": "tok-standalone-1",
                            "auth_session_id": "sess-9",
                            "user": {
                                "id": "user-42",
                                "username": body["username"]
                            }
                        }
                    }))
                }),
            );

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let dir = std::env::temp_dir().join(format!("adeck-standalone-login-{}", Uuid::new_v4()));
        let first = login_standalone(
            &dir,
            StandaloneLoginParams {
                server_url: format!("http://{addr}/"),
                username: "bob".into(),
                password: "password123".into(),
                device_name: Some("dev-linux".into()),
                register_first: true,
            },
        )
        .await
        .unwrap();

        assert_eq!(first.server_url, format!("http://{addr}"));
        assert_eq!(first.username, "bob");
        assert_eq!(first.token, "tok-standalone-1");
        assert_eq!(first.device_name, "dev-linux");
        let first_uuid = first.resolved_installation_id();
        assert!(Uuid::parse_str(&first_uuid).is_ok());

        // Re-login preserves the exact same installation UUID.
        let second = login_standalone(
            &dir,
            StandaloneLoginParams {
                server_url: format!("http://{addr}"),
                username: "bob".into(),
                password: "password123".into(),
                device_name: Some("dev-linux".into()),
                register_first: false,
            },
        )
        .await
        .unwrap();
        assert_eq!(second.resolved_installation_id(), first_uuid);

        server_task.abort();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
