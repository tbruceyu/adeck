//! Embedded SQLite control-plane store for self-hosted `adeck-gateway --standalone`.
//!
//! Provides lightweight local user accounts, revocable bearer sessions, and
//! registered host devices (with X25519 E2EE public key pinning) so anyone can
//! self-host the zero-knowledge E2EE relay as a single static binary without
//! Python, MySQL, or Redis.

use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use adeck_protocol::e2ee::{
    decode_public_key_b64, encode_b64url, public_key_fingerprint_hex, random_bytes, timing_safe_eq,
};
use anyhow::{Context, Result};
use chrono::Utc;
use hmac::{Hmac, Mac};
use rusqlite::{Connection, OptionalExtension, params};
use serde::Serialize;
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::auth::{AuthError, AuthIdentity};

type HmacSha256 = Hmac<Sha256>;

const PBKDF2_ITERATIONS: u32 = 100_000;
const AUTH_RATE_WINDOW: Duration = Duration::from_secs(60);
const MAX_RATE_BUCKETS: usize = 4096;
const VALID_PLATFORMS: &[&str] = &["ios", "macos", "linux", "daemon", "cli", "web"];

#[derive(Debug, Clone)]
pub struct StandaloneConfig {
    pub data_dir: PathBuf,
    pub allow_registration: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct StandaloneUsernameAvailability {
    pub username: String,
    pub valid: bool,
    pub available: bool,
    pub is_current: bool,
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct StandaloneUser {
    pub id: String,
    pub username: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct StandaloneLoginResult {
    pub token: String,
    pub auth_session_id: String,
    pub user: StandaloneUser,
}

#[derive(Debug, Clone, Serialize)]
pub struct StandaloneSessionInfo {
    pub id: String,
    pub device_name: String,
    pub platform: String,
    pub last_seen: String,
    pub is_current: bool,
}

#[derive(Debug, Clone)]
pub struct StandaloneDeviceRecord {
    pub id: String,
    pub user_id: String,
    pub installation_id: String,
    pub name: String,
    pub label: Option<String>,
    pub e2ee_public_key: Option<String>,
    pub last_seen: String,
}

impl StandaloneDeviceRecord {
    pub fn display_name(&self) -> &str {
        self.label
            .as_deref()
            .filter(|s| !s.is_empty())
            .unwrap_or(&self.name)
    }

    pub fn serialize_json(&self, online: Option<(bool, usize)>) -> serde_json::Value {
        let fingerprint = self
            .e2ee_public_key
            .as_deref()
            .and_then(|pk| decode_public_key_b64(pk).ok())
            .map(|raw| public_key_fingerprint_hex(&raw));
        let mut obj = serde_json::json!({
            "id": self.id,
            "name": self.display_name(),
            "host_name": self.name,
            "label": self.label,
            "e2ee_public_key": self.e2ee_public_key,
            "e2ee_key_fingerprint": fingerprint,
        });
        if let Some((is_online, terminal_count)) = online
            && let Some(map) = obj.as_object_mut()
        {
            map.insert("online".into(), serde_json::json!(is_online));
            map.insert("last_seen".into(), serde_json::json!(self.last_seen));
            map.insert("terminal_count".into(), serde_json::json!(terminal_count));
        }
        obj
    }
}

#[derive(Default)]
struct RateLimiter {
    buckets: HashMap<String, VecDeque<Instant>>,
}

impl RateLimiter {
    fn check(&mut self, key: &str, max_per_minute: usize) -> bool {
        let now = Instant::now();
        if self.buckets.len() >= MAX_RATE_BUCKETS && !self.buckets.contains_key(key) {
            self.buckets.retain(|_, q| {
                while let Some(&front) = q.front() {
                    if now.duration_since(front) >= AUTH_RATE_WINDOW {
                        q.pop_front();
                    } else {
                        break;
                    }
                }
                !q.is_empty()
            });
            if self.buckets.len() >= MAX_RATE_BUCKETS {
                self.buckets.clear();
            }
        }
        let q = self.buckets.entry(key.to_string()).or_default();
        while let Some(&front) = q.front() {
            if now.duration_since(front) >= AUTH_RATE_WINDOW {
                q.pop_front();
            } else {
                break;
            }
        }
        if q.len() >= max_per_minute {
            return false;
        }
        q.push_back(now);
        true
    }
}

pub struct StandaloneStore {
    conn: Mutex<Connection>,
    allow_registration: bool,
    rate_limiter: Mutex<RateLimiter>,
}

impl StandaloneStore {
    pub fn open(config: &StandaloneConfig) -> Result<Arc<Self>> {
        std::fs::create_dir_all(&config.data_dir).with_context(|| {
            format!(
                "failed to create standalone data dir {}",
                config.data_dir.display()
            )
        })?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(
                &config.data_dir,
                std::fs::Permissions::from_mode(0o700),
            );
        }

        let db_path = config.data_dir.join("gateway.db");
        let conn = Connection::open(&db_path)
            .with_context(|| format!("failed to open SQLite database {}", db_path.display()))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&db_path, std::fs::Permissions::from_mode(0o600));
        }

        Self::init_schema(&conn)?;
        Ok(Arc::new(Self {
            conn: Mutex::new(conn),
            allow_registration: config.allow_registration,
            rate_limiter: Mutex::new(RateLimiter::default()),
        }))
    }

    /// Creates an ephemeral in-memory store for automated tests.
    pub fn open_in_memory(allow_registration: bool) -> Result<Arc<Self>> {
        let conn = Connection::open_in_memory()?;
        Self::init_schema(&conn)?;
        Ok(Arc::new(Self {
            conn: Mutex::new(conn),
            allow_registration,
            rate_limiter: Mutex::new(RateLimiter::default()),
        }))
    }

    pub fn db_path_in(data_dir: &Path) -> PathBuf {
        data_dir.join("gateway.db")
    }

    pub fn allow_registration(&self) -> bool {
        self.allow_registration
    }

    fn init_schema(conn: &Connection) -> Result<()> {
        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA foreign_keys = ON;
            PRAGMA busy_timeout = 5000;

            CREATE TABLE IF NOT EXISTS users (
                id TEXT PRIMARY KEY,
                username TEXT UNIQUE NOT NULL,
                password_hash TEXT NOT NULL,
                enabled INTEGER NOT NULL DEFAULT 1,
                created_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS login_sessions (
                id TEXT PRIMARY KEY,
                user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                token_hash TEXT UNIQUE NOT NULL,
                device_name TEXT NOT NULL,
                platform TEXT NOT NULL,
                created_at TEXT NOT NULL,
                last_seen TEXT NOT NULL,
                revoked_at TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_login_sessions_user ON login_sessions(user_id);

            CREATE TABLE IF NOT EXISTS devices (
                id TEXT PRIMARY KEY,
                user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                installation_id TEXT NOT NULL,
                name TEXT NOT NULL,
                label TEXT,
                e2ee_public_key TEXT,
                e2ee_key_updated_at TEXT,
                last_seen TEXT NOT NULL,
                created_at TEXT NOT NULL,
                UNIQUE(user_id, installation_id)
            );
            CREATE INDEX IF NOT EXISTS idx_devices_user ON devices(user_id);
            ",
        )?;
        Ok(())
    }

    pub fn check_rate_limit(&self, bucket: &str, max_per_minute: usize) -> Result<(), AuthError> {
        let allowed = self
            .rate_limiter
            .lock()
            .unwrap()
            .check(bucket, max_per_minute);
        if allowed {
            Ok(())
        } else {
            Err(AuthError {
                status: 429,
                code: "rate_limited".into(),
            })
        }
    }

    pub fn register_user(&self, raw_username: &str, password: &str) -> Result<StandaloneUser, AuthError> {
        if !self.allow_registration {
            return Err(AuthError {
                status: 403,
                code: "registration_disabled".into(),
            });
        }
        let username = validate_username(raw_username)?;
        validate_password(password, 8)?;

        let id = Uuid::new_v4().to_string();
        let hash = hash_password(password);
        let ts = iso_now();

        let conn = self.conn.lock().unwrap();
        let res = conn.execute(
            "INSERT INTO users (id, username, password_hash, enabled, created_at) VALUES (?1, ?2, ?3, 1, ?4)",
            params![id, username, hash, ts],
        );
        match res {
            Ok(_) => Ok(StandaloneUser { id, username }),
            Err(rusqlite::Error::SqliteFailure(err, _))
                if err.code == rusqlite::ErrorCode::ConstraintViolation =>
            {
                Err(AuthError {
                    status: 409,
                    code: "username_taken".into(),
                })
            }
            Err(_) => Err(AuthError {
                status: 500,
                code: "internal_error".into(),
            }),
        }
    }

    pub fn login_user(
        &self,
        raw_username: &str,
        password: &str,
        platform: &str,
        device_name: &str,
    ) -> Result<StandaloneLoginResult, AuthError> {
        let username = raw_username.trim().to_ascii_lowercase();
        if username.is_empty() || username.len() > 64 {
            return Err(AuthError {
                status: 400,
                code: "invalid_username".into(),
            });
        }
        validate_password(password, 1)?;
        if !VALID_PLATFORMS.contains(&platform) {
            return Err(AuthError {
                status: 400,
                code: "invalid_platform".into(),
            });
        }
        if device_name.is_empty() || device_name.len() > 128 {
            return Err(AuthError {
                status: 400,
                code: "invalid_device_name".into(),
            });
        }

        let user_row: Option<(String, String, String, i64)> = {
            let conn = self.conn.lock().unwrap();
            conn.query_row(
                "SELECT id, username, password_hash, enabled FROM users WHERE username = ?1",
                params![username],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
            )
            .optional()
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?
        };

        let Some((user_id, stored_username, password_hash, enabled)) = user_row else {
            return Err(AuthError {
                status: 401,
                code: "invalid_credentials".into(),
            });
        };
        if !verify_password(password, &password_hash) {
            return Err(AuthError {
                status: 401,
                code: "invalid_credentials".into(),
            });
        }
        if enabled == 0 {
            return Err(AuthError {
                status: 401,
                code: "account_disabled".into(),
            });
        }

        let token = generate_bearer_token();
        let digest = sha256_hex(token.as_bytes());
        let session_id = Uuid::new_v4().to_string();
        let ts = iso_now();

        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO login_sessions (id, user_id, token_hash, device_name, platform, created_at, last_seen, revoked_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?6, NULL)",
            params![session_id, user_id, digest, device_name, platform, ts],
        )
        .map_err(|_| AuthError {
            status: 500,
            code: "internal_error".into(),
        })?;

        Ok(StandaloneLoginResult {
            token,
            auth_session_id: session_id,
            user: StandaloneUser {
                id: user_id,
                username: stored_username,
            },
        })
    }

    pub fn authenticate_bearer(&self, bearer: Option<&str>) -> Result<AuthIdentity, AuthError> {
        let Some(token) = bearer.map(str::trim).filter(|s| !s.is_empty()) else {
            return Err(AuthError {
                status: 401,
                code: "unauthorized".into(),
            });
        };
        let digest = sha256_hex(token.as_bytes());
        let conn = self.conn.lock().unwrap();
        let row: Option<(String, String, String, Option<String>, i64)> = conn
            .query_row(
                "SELECT s.id, s.user_id, s.platform, s.revoked_at, u.enabled
                 FROM login_sessions s
                 JOIN users u ON u.id = s.user_id
                 WHERE s.token_hash = ?1",
                params![digest],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .optional()
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;

        let Some((login_id, user_id, platform, revoked_at, enabled)) = row else {
            return Err(AuthError {
                status: 401,
                code: "unauthorized".into(),
            });
        };
        if revoked_at.is_some() {
            return Err(AuthError {
                status: 401,
                code: "session_revoked".into(),
            });
        }
        if enabled == 0 {
            return Err(AuthError {
                status: 401,
                code: "account_disabled".into(),
            });
        }

        let _ = conn.execute(
            "UPDATE login_sessions SET last_seen = ?1 WHERE id = ?2",
            params![iso_now(), login_id],
        );

        Ok(AuthIdentity {
            login_id,
            user_id,
            platform,
        })
    }

    pub fn get_user(&self, user_id: &str) -> Result<StandaloneUser, AuthError> {
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            "SELECT id, username FROM users WHERE id = ?1",
            params![user_id],
            |r| {
                Ok(StandaloneUser {
                    id: r.get(0)?,
                    username: r.get(1)?,
                })
            },
        )
        .optional()
        .map_err(|_| AuthError {
            status: 500,
            code: "internal_error".into(),
        })?
        .ok_or_else(|| AuthError {
            status: 401,
            code: "account_disabled".into(),
        })
    }

    pub fn check_username_availability(
        &self,
        user_id: &str,
        raw_username: &str,
    ) -> Result<StandaloneUsernameAvailability, AuthError> {
        let candidate = raw_username.trim().to_ascii_lowercase();
        if validate_username(&candidate).is_err() {
            return Ok(StandaloneUsernameAvailability {
                username: candidate,
                valid: false,
                available: false,
                is_current: false,
                reason: Some("invalid_username".into()),
            });
        }
        let user = self.get_user(user_id)?;
        if user.username.eq_ignore_ascii_case(&candidate) {
            return Ok(StandaloneUsernameAvailability {
                username: candidate,
                valid: true,
                available: true,
                is_current: true,
                reason: None,
            });
        }
        let conn = self.conn.lock().unwrap();
        let taken: Option<String> = conn
            .query_row(
                "SELECT id FROM users WHERE LOWER(username) = ?1 AND id != ?2",
                params![candidate, user_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        let is_taken = taken.is_some();
        Ok(StandaloneUsernameAvailability {
            username: candidate,
            valid: true,
            available: !is_taken,
            is_current: false,
            reason: if is_taken {
                Some("username_taken".into())
            } else {
                None
            },
        })
    }

    pub fn update_credentials(
        &self,
        user_id: &str,
        raw_username: Option<&str>,
        current_password: Option<&str>,
        new_password: Option<&str>,
    ) -> Result<StandaloneUser, AuthError> {
        let next_username = match raw_username {
            Some(raw) => Some(validate_username(raw)?),
            None => None,
        };
        let next_password = match new_password {
            Some(pw) if !pw.is_empty() => {
                validate_password(pw, 8)?;
                Some(pw)
            }
            _ => None,
        };
        if next_username.is_none() && next_password.is_none() {
            return Err(AuthError {
                status: 400,
                code: "invalid_request".into(),
            });
        }

        let conn = self.conn.lock().unwrap();
        let (stored_username, stored_hash, enabled): (String, String, i64) = conn
            .query_row(
                "SELECT username, password_hash, enabled FROM users WHERE id = ?1",
                params![user_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?
            .ok_or_else(|| AuthError {
                status: 401,
                code: "account_disabled".into(),
            })?;
        if enabled == 0 {
            return Err(AuthError {
                status: 401,
                code: "account_disabled".into(),
            });
        }

        if let Some(ref candidate) = next_username
            && !stored_username.eq_ignore_ascii_case(candidate)
        {
            let conflict: Option<String> = conn
                .query_row(
                    "SELECT id FROM users WHERE LOWER(username) = ?1 AND id != ?2",
                    params![candidate, user_id],
                    |r| r.get(0),
                )
                .optional()
                .map_err(|_| AuthError {
                    status: 500,
                    code: "internal_error".into(),
                })?;
            if conflict.is_some() {
                return Err(AuthError {
                    status: 409,
                    code: "username_taken".into(),
                });
            }
        }

        let next_hash = if let Some(pw) = next_password {
            if !stored_hash.is_empty() {
                let Some(cur) = current_password.filter(|s| !s.is_empty()) else {
                    return Err(AuthError {
                        status: 401,
                        code: "invalid_current_password".into(),
                    });
                };
                if !verify_password(cur, &stored_hash) {
                    return Err(AuthError {
                        status: 401,
                        code: "invalid_current_password".into(),
                    });
                }
            }
            Some(hash_password(pw))
        } else {
            None
        };

        let final_username = next_username.unwrap_or(stored_username);
        let final_hash = next_hash.unwrap_or(stored_hash);
        match conn.execute(
            "UPDATE users SET username = ?1, password_hash = ?2 WHERE id = ?3",
            params![final_username, final_hash, user_id],
        ) {
            Ok(_) => Ok(StandaloneUser {
                id: user_id.to_string(),
                username: final_username,
            }),
            Err(rusqlite::Error::SqliteFailure(err, _))
                if err.code == rusqlite::ErrorCode::ConstraintViolation =>
            {
                Err(AuthError {
                    status: 409,
                    code: "username_taken".into(),
                })
            }
            Err(_) => Err(AuthError {
                status: 500,
                code: "internal_error".into(),
            }),
        }
    }

    pub fn list_sessions(
        &self,
        user_id: &str,
        current_login_id: &str,
    ) -> Result<Vec<StandaloneSessionInfo>, AuthError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(
                "SELECT id, device_name, platform, last_seen
                 FROM login_sessions
                 WHERE user_id = ?1 AND revoked_at IS NULL
                 ORDER BY last_seen DESC, created_at DESC",
            )
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        let rows = stmt
            .query_map(params![user_id], |r| {
                let id: String = r.get(0)?;
                Ok(StandaloneSessionInfo {
                    is_current: id == current_login_id,
                    id,
                    device_name: r.get(1)?,
                    platform: r.get(2)?,
                    last_seen: r.get(3)?,
                })
            })
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        let mut out = Vec::new();
        for row in rows {
            if let Ok(item) = row {
                out.push(item);
            }
        }
        Ok(out)
    }

    pub fn update_session_device_name(
        &self,
        user_id: &str,
        login_id: &str,
        raw_name: &str,
    ) -> Result<StandaloneSessionInfo, AuthError> {
        let normalized = raw_name
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        let char_len = normalized.chars().count();
        if char_len == 0
            || char_len > 128
            || normalized.chars().any(|ch| ch.is_control())
        {
            return Err(AuthError {
                status: 400,
                code: "invalid_device_name".into(),
            });
        }
        let ts = iso_now();
        let conn = self.conn.lock().unwrap();
        let affected = conn
            .execute(
                "UPDATE login_sessions
                 SET device_name = ?1, last_seen = ?2
                 WHERE id = ?3 AND user_id = ?4 AND revoked_at IS NULL",
                params![normalized, ts, login_id, user_id],
            )
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        if affected == 0 {
            return Err(AuthError {
                status: 404,
                code: "not_found".into(),
            });
        }
        let platform: String = conn
            .query_row(
                "SELECT platform FROM login_sessions WHERE id = ?1 AND user_id = ?2",
                params![login_id, user_id],
                |r| r.get(0),
            )
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        Ok(StandaloneSessionInfo {
            id: login_id.to_string(),
            device_name: normalized,
            platform,
            last_seen: ts,
            is_current: true,
        })
    }

    pub fn revoke_session(&self, user_id: &str, session_id: &str) -> Result<bool, AuthError> {
        let conn = self.conn.lock().unwrap();
        let affected = conn
            .execute(
                "UPDATE login_sessions SET revoked_at = ?1 WHERE id = ?2 AND user_id = ?3",
                params![iso_now(), session_id, user_id],
            )
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        Ok(affected > 0)
    }

    /// Permanently deletes all sessions and devices for `user_id` and logically
    /// anonymizes/disables the `users` tombstone row so credentials can never be
    /// reused to sign in and the original username is freed immediately.
    pub fn delete_user_account(&self, user_id: &str) -> Result<Vec<String>, AuthError> {
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction().map_err(|_| AuthError {
            status: 500,
            code: "internal_error".into(),
        })?;
        let mut active_sessions = Vec::new();
        {
            let mut stmt = tx
                .prepare("SELECT id FROM login_sessions WHERE user_id = ?1 AND revoked_at IS NULL")
                .map_err(|_| AuthError {
                    status: 500,
                    code: "internal_error".into(),
                })?;
            let rows = stmt
                .query_map(params![user_id], |r| r.get::<_, String>(0))
                .map_err(|_| AuthError {
                    status: 500,
                    code: "internal_error".into(),
                })?;
            for row in rows {
                if let Ok(id) = row {
                    active_sessions.push(id);
                }
            }
        }
        tx.execute("DELETE FROM devices WHERE user_id = ?1", params![user_id])
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        tx.execute("DELETE FROM login_sessions WHERE user_id = ?1", params![user_id])
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        let compact_id: String = user_id.chars().filter(|c| *c != '-').take(24).collect();
        let tombstone_username = format!("deleted_{compact_id}");
        tx.execute(
            "UPDATE users SET enabled = 0, username = ?1, password_hash = '' WHERE id = ?2",
            params![tombstone_username, user_id],
        )
        .map_err(|_| AuthError {
            status: 500,
            code: "internal_error".into(),
        })?;
        tx.commit().map_err(|_| AuthError {
            status: 500,
            code: "internal_error".into(),
        })?;
        Ok(active_sessions)
    }

    pub fn register_device(
        &self,
        user_id: &str,
        installation_id: &str,
        name: &str,
        e2ee_public_key: Option<&str>,
    ) -> Result<StandaloneDeviceRecord, AuthError> {
        let parsed_install = Uuid::parse_str(installation_id)
            .map_err(|_| AuthError {
                status: 400,
                code: "invalid_installation_id".into(),
            })?
            .to_string();
        if name.is_empty() || name.len() > 128 {
            return Err(AuthError {
                status: 400,
                code: "invalid_name".into(),
            });
        }
        let validated_pubkey = match e2ee_public_key {
            Some(raw) => {
                let trimmed = raw.trim();
                decode_public_key_b64(trimmed).map_err(|_| AuthError {
                    status: 400,
                    code: "invalid_e2ee_public_key".into(),
                })?;
                Some(trimmed.to_string())
            }
            None => None,
        };

        let ts = iso_now();
        let conn = self.conn.lock().unwrap();
        let existing: Option<(String, Option<String>, Option<String>)> = conn
            .query_row(
                "SELECT id, label, e2ee_public_key FROM devices WHERE user_id = ?1 AND installation_id = ?2",
                params![user_id, parsed_install],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;

        if let Some((device_id, label, old_pubkey)) = existing {
            let final_pubkey = validated_pubkey.clone().or(old_pubkey.clone());
            if validated_pubkey.is_some() && validated_pubkey != old_pubkey {
                conn.execute(
                    "UPDATE devices SET name = ?1, last_seen = ?2, e2ee_public_key = ?3, e2ee_key_updated_at = ?2 WHERE id = ?4",
                    params![name, ts, validated_pubkey, device_id],
                )
            } else {
                conn.execute(
                    "UPDATE devices SET name = ?1, last_seen = ?2 WHERE id = ?3",
                    params![name, ts, device_id],
                )
            }
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
            Ok(StandaloneDeviceRecord {
                id: device_id,
                user_id: user_id.to_string(),
                installation_id: parsed_install,
                name: name.to_string(),
                label,
                e2ee_public_key: final_pubkey,
                last_seen: ts,
            })
        } else {
            let device_id = Uuid::new_v4().to_string();
            let key_ts = validated_pubkey.as_ref().map(|_| ts.clone());
            conn.execute(
                "INSERT INTO devices (id, user_id, installation_id, name, label, e2ee_public_key, e2ee_key_updated_at, last_seen, created_at)
                 VALUES (?1, ?2, ?3, ?4, NULL, ?5, ?6, ?7, ?7)",
                params![device_id, user_id, parsed_install, name, validated_pubkey, key_ts, ts],
            )
            .map_err(|_| AuthError {
                status: 409,
                code: "registration_conflict".into(),
            })?;
            Ok(StandaloneDeviceRecord {
                id: device_id,
                user_id: user_id.to_string(),
                installation_id: parsed_install,
                name: name.to_string(),
                label: None,
                e2ee_public_key: validated_pubkey,
                last_seen: ts,
            })
        }
    }

    pub fn update_device_label(
        &self,
        user_id: &str,
        device_id: &str,
        label: Option<&str>,
    ) -> Result<StandaloneDeviceRecord, AuthError> {
        let mut device = self.get_device_for_user(user_id, device_id)?;
        let normalized = match label {
            None => None,
            Some(raw) => {
                if raw.contains('\0') || raw.contains('\r') || raw.contains('\n') {
                    return Err(AuthError {
                        status: 400,
                        code: "invalid_label".into(),
                    });
                }
                let trimmed = raw.trim();
                if trimmed.is_empty() || trimmed == device.name {
                    None
                } else if trimmed.chars().count() > 128 {
                    return Err(AuthError {
                        status: 400,
                        code: "invalid_label".into(),
                    });
                } else {
                    Some(trimmed.to_string())
                }
            }
        };
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE devices SET label = ?1 WHERE id = ?2 AND user_id = ?3",
            params![normalized, device_id, user_id],
        )
        .map_err(|_| AuthError {
            status: 500,
            code: "internal_error".into(),
        })?;
        device.label = normalized;
        Ok(device)
    }

    pub fn get_device_by_installation_id(
        &self,
        user_id: &str,
        installation_id: &str,
    ) -> Result<Option<StandaloneDeviceRecord>, AuthError> {
        let parsed_install = Uuid::parse_str(installation_id.trim())
            .map_err(|_| AuthError {
                status: 400,
                code: "invalid_installation_id".into(),
            })?
            .to_string();
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            "SELECT id, user_id, installation_id, name, label, e2ee_public_key, last_seen
             FROM devices WHERE user_id = ?1 AND installation_id = ?2",
            params![user_id, parsed_install],
            |r| {
                Ok(StandaloneDeviceRecord {
                    id: r.get(0)?,
                    user_id: r.get(1)?,
                    installation_id: r.get(2)?,
                    name: r.get(3)?,
                    label: r.get(4)?,
                    e2ee_public_key: r.get(5)?,
                    last_seen: r.get(6)?,
                })
            },
        )
        .optional()
        .map_err(|_| AuthError {
            status: 500,
            code: "internal_error".into(),
        })
    }

    pub fn delete_device(&self, user_id: &str, device_id: &str) -> Result<(), AuthError> {
        let conn = self.conn.lock().unwrap();
        let affected = conn
            .execute(
                "DELETE FROM devices WHERE id = ?1 AND user_id = ?2",
                params![device_id, user_id],
            )
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        if affected == 0 {
            return Err(AuthError {
                status: 404,
                code: "not_found".into(),
            });
        }
        Ok(())
    }

    pub fn get_device_for_user(
        &self,
        user_id: &str,
        device_id: &str,
    ) -> Result<StandaloneDeviceRecord, AuthError> {
        let conn = self.conn.lock().unwrap();
        conn.query_row(
            "SELECT id, user_id, installation_id, name, label, e2ee_public_key, last_seen
             FROM devices WHERE id = ?1 AND user_id = ?2",
            params![device_id, user_id],
            |r| {
                Ok(StandaloneDeviceRecord {
                    id: r.get(0)?,
                    user_id: r.get(1)?,
                    installation_id: r.get(2)?,
                    name: r.get(3)?,
                    label: r.get(4)?,
                    e2ee_public_key: r.get(5)?,
                    last_seen: r.get(6)?,
                })
            },
        )
        .optional()
        .map_err(|_| AuthError {
            status: 500,
            code: "internal_error".into(),
        })?
        .ok_or_else(|| AuthError {
            status: 404,
            code: "not_found".into(),
        })
    }

    pub fn list_devices(&self, user_id: &str) -> Result<Vec<StandaloneDeviceRecord>, AuthError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare(
                "SELECT id, user_id, installation_id, name, label, e2ee_public_key, last_seen
                 FROM devices WHERE user_id = ?1 ORDER BY created_at ASC",
            )
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        let rows = stmt
            .query_map(params![user_id], |r| {
                Ok(StandaloneDeviceRecord {
                    id: r.get(0)?,
                    user_id: r.get(1)?,
                    installation_id: r.get(2)?,
                    name: r.get(3)?,
                    label: r.get(4)?,
                    e2ee_public_key: r.get(5)?,
                    last_seen: r.get(6)?,
                })
            })
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        let mut out = Vec::new();
        for row in rows {
            if let Ok(item) = row {
                out.push(item);
            }
        }
        Ok(out)
    }

    pub fn list_user_device_ids(&self, user_id: &str) -> Result<Vec<String>, AuthError> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn
            .prepare("SELECT id FROM devices WHERE user_id = ?1")
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        let rows = stmt
            .query_map(params![user_id], |r| r.get::<_, String>(0))
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        let mut out = Vec::new();
        for row in rows {
            if let Ok(id) = row {
                out.push(id);
            }
        }
        Ok(out)
    }

    pub fn verify_device_ownership(
        &self,
        user_id: &str,
        device_id: &str,
        touch: bool,
        login_id: Option<&str>,
        e2ee_public_key: Option<&str>,
    ) -> Result<bool, AuthError> {
        let conn = self.conn.lock().unwrap();
        let existing: Option<Option<String>> = conn
            .query_row(
                "SELECT e2ee_public_key FROM devices WHERE id = ?1 AND user_id = ?2",
                params![device_id, user_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| AuthError {
                status: 500,
                code: "internal_error".into(),
            })?;
        let Some(stored_pubkey) = existing else {
            return Ok(false);
        };

        if let Some(provided) = e2ee_public_key {
            let trimmed = provided.trim();
            if let Some(ref existing_key) = stored_pubkey
                && existing_key != trimmed
            {
                return Err(AuthError {
                    status: 403,
                    code: "host_key_mismatch".into(),
                });
            }
            if stored_pubkey.is_none() {
                decode_public_key_b64(trimmed).map_err(|_| AuthError {
                    status: 400,
                    code: "invalid_e2ee_public_key".into(),
                })?;
                let ts = iso_now();
                let _ = conn.execute(
                    "UPDATE devices SET e2ee_public_key = ?1, e2ee_key_updated_at = ?2, last_seen = ?2 WHERE id = ?3",
                    params![trimmed, ts, device_id],
                );
            }
        }

        if touch {
            let ts = iso_now();
            let _ = conn.execute(
                "UPDATE devices SET last_seen = ?1 WHERE id = ?2",
                params![ts, device_id],
            );
            if let Some(lid) = login_id {
                let _ = conn.execute(
                    "UPDATE login_sessions SET last_seen = ?1 WHERE id = ?2",
                    params![ts, lid],
                );
            }
        }
        Ok(true)
    }
}

fn iso_now() -> String {
    Utc::now().format("%Y-%m-%dT%H:%M:%S%.6fZ").to_string()
}

fn validate_username(raw: &str) -> Result<String, AuthError> {
    let username = raw.trim().to_ascii_lowercase();
    let valid = (3..=64).contains(&username.len())
        && username
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'.' | b'-'));
    if !valid {
        return Err(AuthError {
            status: 400,
            code: "invalid_username".into(),
        });
    }
    Ok(username)
}

fn validate_password(password: &str, min_len: usize) -> Result<(), AuthError> {
    let len = password.chars().count();
    if len < min_len || len > 256 {
        return Err(AuthError {
            status: 400,
            code: "invalid_password".into(),
        });
    }
    Ok(())
}

fn generate_bearer_token() -> String {
    let raw = random_bytes::<36>();
    encode_b64url(&raw)
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    hex::encode(digest)
}

fn pbkdf2_hmac_sha256(password: &[u8], salt: &[u8], iterations: u32) -> [u8; 32] {
    let mut mac = HmacSha256::new_from_slice(password).expect("HMAC accepts any key size");
    mac.update(salt);
    mac.update(&1u32.to_be_bytes());
    let mut u: [u8; 32] = mac.finalize().into_bytes().into();
    let mut out = u;
    for _ in 1..iterations {
        let mut next = HmacSha256::new_from_slice(password).expect("HMAC accepts any key size");
        next.update(&u);
        u = next.finalize().into_bytes().into();
        for (o, b) in out.iter_mut().zip(u.iter()) {
            *o ^= *b;
        }
    }
    out
}

fn hash_password(password: &str) -> String {
    let salt = random_bytes::<16>();
    let dk = pbkdf2_hmac_sha256(password.as_bytes(), &salt, PBKDF2_ITERATIONS);
    format!(
        "pbkdf2_sha256${PBKDF2_ITERATIONS}${}${}",
        hex::encode(salt),
        hex::encode(dk)
    )
}

fn verify_password(password: &str, encoded: &str) -> bool {
    let mut parts = encoded.split('$');
    let Some("pbkdf2_sha256") = parts.next() else {
        return false;
    };
    let Some(iter_str) = parts.next() else {
        return false;
    };
    let Ok(iterations) = iter_str.parse::<u32>() else {
        return false;
    };
    if iterations == 0 || iterations > 2_000_000 {
        return false;
    }
    let (Some(salt_hex), Some(dk_hex), None) = (parts.next(), parts.next(), parts.next()) else {
        return false;
    };
    let (Ok(salt), Ok(expected_dk)) = (hex::decode(salt_hex), hex::decode(dk_hex)) else {
        return false;
    };
    if expected_dk.len() != 32 {
        return false;
    }
    let actual = pbkdf2_hmac_sha256(password.as_bytes(), &salt, iterations);
    timing_safe_eq(&actual, &expected_dk)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pbkdf2_matches_rfc6070_sha256_vector() {
        // Test vector: password="password", salt="salt", c=2, dkLen=32
        let dk = pbkdf2_hmac_sha256(b"password", b"salt", 2);
        assert_eq!(
            hex::encode(dk),
            "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43"
        );
    }

    #[test]
    fn password_hash_roundtrip_and_rejection() {
        let encoded = hash_password("correct-horse-battery");
        assert!(verify_password("correct-horse-battery", &encoded));
        assert!(!verify_password("wrong-password", &encoded));
    }

    #[test]
    fn store_register_login_session_revoke_and_device_key_pinning() {
        let store = StandaloneStore::open_in_memory(true).unwrap();
        let user = store.register_user("Alice_01", "secret1234").unwrap();
        assert_eq!(user.username, "alice_01");

        // Duplicate username rejected with 409.
        let dup = store.register_user("alice_01", "anotherpass").unwrap_err();
        assert_eq!(dup.status, 409);
        assert_eq!(dup.code, "username_taken");

        let login = store
            .login_user("alice_01", "secret1234", "macos", "Studio Mac")
            .unwrap();
        let auth = store.authenticate_bearer(Some(&login.token)).unwrap();
        assert_eq!(auth.user_id, user.id);
        assert_eq!(auth.login_id, login.auth_session_id);

        // Register device with E2EE public key and verify ownership + mismatch rejection.
        let kp1 = adeck_protocol::e2ee::E2eeKeypair::generate();
        let kp2 = adeck_protocol::e2ee::E2eeKeypair::generate();
        let install_id = Uuid::new_v4().to_string();
        let dev = store
            .register_device(&user.id, &install_id, "MacBook", Some(&kp1.public_key_b64()))
            .unwrap();
        assert!(
            store
                .verify_device_ownership(
                    &user.id,
                    &dev.id,
                    true,
                    Some(&auth.login_id),
                    Some(&kp1.public_key_b64())
                )
                .unwrap()
        );
        let mismatch = store
            .verify_device_ownership(
                &user.id,
                &dev.id,
                true,
                Some(&auth.login_id),
                Some(&kp2.public_key_b64()),
            )
            .unwrap_err();
        assert_eq!(mismatch.code, "host_key_mismatch");

        // Revoking session invalidates bearer immediately.
        assert!(store.revoke_session(&user.id, &login.auth_session_id).unwrap());
        let revoked = store.authenticate_bearer(Some(&login.token)).unwrap_err();
        assert_eq!(revoked.status, 401);
        assert_eq!(revoked.code, "session_revoked");
    }

    #[test]
    fn registration_disabled_rejects_new_accounts() {
        let store = StandaloneStore::open_in_memory(false).unwrap();
        let err = store.register_user("newuser", "secret1234").unwrap_err();
        assert_eq!(err.status, 403);
        assert_eq!(err.code, "registration_disabled");
    }

    #[test]
    fn update_credentials_enforces_global_uniqueness_and_current_password() {
        let store = StandaloneStore::open_in_memory(true).unwrap();
        let alice = store.register_user("alice", "secret1234").unwrap();
        let _bob = store.register_user("bob", "secret5678").unwrap();

        let taken = store.check_username_availability(&alice.id, "BOB").unwrap();
        assert!(taken.valid && !taken.available && taken.reason.as_deref() == Some("username_taken"));

        let own = store.check_username_availability(&alice.id, "alice").unwrap();
        assert!(own.valid && own.available && own.is_current);

        let err = store
            .update_credentials(&alice.id, Some("bob"), None, None)
            .unwrap_err();
        assert_eq!(err.status, 409);
        assert_eq!(err.code, "username_taken");

        let bad_pw = store
            .update_credentials(&alice.id, None, Some("wrong"), Some("newsecret123"))
            .unwrap_err();
        assert_eq!(bad_pw.status, 401);
        assert_eq!(bad_pw.code, "invalid_current_password");

        let updated = store
            .update_credentials(&alice.id, Some("Alice.Dev"), Some("secret1234"), Some("newsecret123"))
            .unwrap();
        assert_eq!(updated.username, "alice.dev");
        assert!(store
            .login_user("alice.dev", "newsecret123", "macos", "Mac")
            .is_ok());
    }

    #[test]
    fn lookup_by_installation_id_and_delete_device_enforce_ownership() {
        let store = StandaloneStore::open_in_memory(true).unwrap();
        let alice = store.register_user("alice", "secret1234").unwrap();
        let bob = store.register_user("bob", "secret5678").unwrap();
        let install_id = Uuid::new_v4().to_string();
        let dev = store
            .register_device(&alice.id, &install_id, "Alice Mac", None)
            .unwrap();

        let found = store
            .get_device_by_installation_id(&alice.id, &install_id.to_uppercase())
            .unwrap()
            .expect("must find device by case-insensitive UUID");
        assert_eq!(found.id, dev.id);

        // Another user cannot delete Alice's device.
        let forbidden = store.delete_device(&bob.id, &dev.id).unwrap_err();
        assert_eq!(forbidden.status, 404);

        store.delete_device(&alice.id, &dev.id).unwrap();
        assert!(
            store
                .get_device_by_installation_id(&alice.id, &install_id)
                .unwrap()
                .is_none()
        );
    }
}
