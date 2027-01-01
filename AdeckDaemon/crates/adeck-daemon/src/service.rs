use std::path::PathBuf;

use anyhow::{Context, Result};
use adeck_daemon_core::EngineConfig;

/// Install a user-level background daemon (macOS LaunchAgent or Linux systemd user unit).
pub fn install_daemon(config: &EngineConfig) -> Result<PathBuf> {
    let exe = std::env::current_exe().context("failed to determine current adeck-daemon binary path")?;
    let logs_dir = config.logs_dir();
    std::fs::create_dir_all(&logs_dir)?;

    #[cfg(target_os = "macos")]
    {
        let log_file = config.log_file_path();
        let home = std::env::var("HOME").context("HOME is not set")?;
        let agents_dir = PathBuf::from(home).join("Library/LaunchAgents");
        std::fs::create_dir_all(&agents_dir)?;
        let plist_path = agents_dir.join("dev.adeck.adeck-daemon.plist");
        let http_bind_entry = config
            .http_bind
            .as_deref()
            .map(|bind| {
                format!(
                    "\n    <key>ADECK_DAEMON_HTTP_BIND</key>\n    <string>{bind}</string>"
                )
            })
            .unwrap_or_default();
        let plist = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>dev.adeck.adeck-daemon</string>
  <key>ProgramArguments</key>
  <array>
    <string>{exe}</string>
    <string>serve</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>WorkingDirectory</key>
  <string>{data_dir}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>ADECK_DAEMON_DATA_DIR</key>
    <string>{data_dir}</string>{http_bind_entry}
  </dict>
  <key>StandardOutPath</key>
  <string>{log_file}</string>
  <key>StandardErrorPath</key>
  <string>{log_file}</string>
</dict>
</plist>
"#,
            exe = exe.display(),
            data_dir = config.data_dir.display(),
            http_bind_entry = http_bind_entry,
            log_file = log_file.display(),
        );
        std::fs::write(&plist_path, plist)?;
        Ok(plist_path)
    }

    #[cfg(not(target_os = "macos"))]
    {
        let home = std::env::var("HOME").context("HOME is not set")?;
        let unit_dir = PathBuf::from(home).join(".config/systemd/user");
        std::fs::create_dir_all(&unit_dir)?;
        let unit_path = unit_dir.join("adeck-daemon.service");
        let http_bind_line = config
            .http_bind
            .as_deref()
            .map(|bind| format!("Environment=ADECK_DAEMON_HTTP_BIND={bind}\n"))
            .unwrap_or_default();
        let unit = format!(
            "[Unit]\nDescription=AdeckDaemon Orchestration Engine\nAfter=network-online.target\n\n\
             [Service]\nType=simple\nExecStart={exe} serve\nRestart=on-failure\nRestartSec=5\n\
             Environment=ADECK_DAEMON_DATA_DIR={data_dir}\n{http_bind_line}\n\
             [Install]\nWantedBy=default.target\n",
            exe = exe.display(),
            data_dir = config.data_dir.display(),
            http_bind_line = http_bind_line,
        );
        std::fs::write(&unit_path, unit)?;
        Ok(unit_path)
    }
}

pub fn remove_daemon() -> Result<Option<PathBuf>> {
    let home = std::env::var("HOME").context("HOME is not set")?;
    #[cfg(target_os = "macos")]
    let path = PathBuf::from(home).join("Library/LaunchAgents/dev.adeck.adeck-daemon.plist");
    #[cfg(not(target_os = "macos"))]
    let path = PathBuf::from(home).join(".config/systemd/user/adeck-daemon.service");

    if path.exists() {
        std::fs::remove_file(&path)?;
        Ok(Some(path))
    } else {
        Ok(None)
    }
}
