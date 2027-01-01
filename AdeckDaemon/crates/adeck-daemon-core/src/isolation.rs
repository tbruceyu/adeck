use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use chrono::{DateTime, Local, Utc};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::config::restrict_dir_permissions;

/// Canonical logical session key builders enforcing automatic channel & topic isolation.
pub struct SessionKey;

impl SessionKey {
    /// Feishu/Lark topic-scoped session key: every top-level message creates a fresh
    /// isolated session, while replies inside the topic share the same key.
    pub fn feishu(
        profile: &str,
        chat_type: &str,
        chat_id: &str,
        root_id_or_msg_id: &str,
    ) -> String {
        format!(
            "feishu:{}:{}:{}:root:{}",
            sanitize_segment(profile),
            sanitize_segment(chat_type),
            sanitize_segment(chat_id),
            sanitize_segment(root_id_or_msg_id)
        )
    }

    pub fn feishu_thread_alias(
        profile: &str,
        chat_type: &str,
        chat_id: &str,
        thread_id: &str,
    ) -> String {
        format!(
            "feishu:{}:{}:{}:thread:{}",
            sanitize_segment(profile),
            sanitize_segment(chat_type),
            sanitize_segment(chat_id),
            sanitize_segment(thread_id)
        )
    }

    /// WeChat Claw isolated session key (supports explicit `/new` and `/switch`).
    pub fn wechat_claw(account_id: &str, user_id: &str, session_slot: &str) -> String {
        format!(
            "wechat:{}:{}:{}",
            sanitize_segment(account_id),
            sanitize_segment(user_id),
            sanitize_segment(session_slot)
        )
    }

    /// Adeck macOS desktop client conversation key.
    pub fn mac_client(conversation_id: &str) -> String {
        format!("mac:{}", sanitize_segment(conversation_id))
    }

    /// Cron / automation run key.
    pub fn cron_run(job_id: &str, run_id: &str) -> String {
        format!("cron:{}:run:{}", sanitize_segment(job_id), sanitize_segment(run_id))
    }

    /// Direct CLI / API session key.
    pub fn cli(slot: &str) -> String {
        format!("cli:{}", sanitize_segment(slot))
    }
}

fn sanitize_segment(input: &str) -> String {
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return "default".to_string();
    }
    trimmed
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.' | '@') {
                c
            } else {
                '_'
            }
        })
        .collect()
}

/// Deterministic 16-hex-char directory digest for a logical `session_key`.
pub fn session_home_digest(session_key: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(session_key.as_bytes());
    let full = hex::encode(hasher.finalize());
    full[..16].to_string()
}

/// Cryptographically unique per-dispatch lease token (never persisted in plaintext in SQLite).
pub fn mint_lease_token() -> String {
    format!(
        "{}{}",
        Uuid::new_v4().simple(),
        Uuid::new_v4().simple()
    )
}

pub fn hash_lease_token(token: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(token.as_bytes());
    hex::encode(hasher.finalize())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkerLease {
    pub dispatch_id: String,
    pub session_id: String,
    pub attempt: u32,
    pub token: String,
    pub token_hash: String,
}

impl WorkerLease {
    pub fn mint(dispatch_id: impl Into<String>, session_id: impl Into<String>, attempt: u32) -> Self {
        let token = mint_lease_token();
        let token_hash = hash_lease_token(&token);
        Self {
            dispatch_id: dispatch_id.into(),
            session_id: session_id.into(),
            attempt,
            token,
            token_hash,
        }
    }
}

/// Persisted metadata inside each isolated runtime home (`runtime-binding.json`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RuntimeHomeBinding {
    pub version: u32,
    pub session_key: String,
    pub owner_digest: String,
    pub executor: String,
    pub target_id: String,
    pub created_at: DateTime<Utc>,
    pub last_materialized_at: DateTime<Utc>,
}

/// Per-turn read-only context written into the runtime home (`turn-context.json`),
/// mirroring AgentBox's `turncontext.py` fence.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnContextDocument {
    pub version: u32,
    pub session_id: String,
    pub session_key: String,
    pub dispatch_id: String,
    pub attempt: u32,
    pub target_id: String,
    pub target_name: String,
    pub executor: String,
    pub socket_path: String,
    pub lease_token: String,
    pub issued_at: DateTime<Utc>,
}

/// Disk usage metadata for one isolated runtime-home `<digest>` directory.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RuntimeHomeDiskEntry {
    pub digest: String,
    pub path: String,
    pub session_key: Option<String>,
    pub executors: Vec<String>,
    pub size_bytes: u64,
    pub file_count: u64,
    pub last_modified_at: Option<DateTime<Utc>>,
}

/// Compute total logical size, regular file count, and latest recursive modification
/// time under `path` without following symlinks.
pub fn dir_size_and_latest_mtime(path: &Path) -> (u64, u64, Option<SystemTime>) {
    let Ok(meta) = std::fs::symlink_metadata(path) else {
        return (0, 0, None);
    };
    if meta.file_type().is_symlink() {
        return (0, 0, meta.modified().ok());
    }
    if meta.is_file() {
        return (meta.len(), 1, meta.modified().ok());
    }
    if !meta.is_dir() {
        return (0, 0, meta.modified().ok());
    }
    let mut total_bytes = 0u64;
    let mut file_count = 0u64;
    let mut latest = meta.modified().ok();
    let mut stack = vec![path.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let entry_path = entry.path();
            let Ok(entry_meta) = std::fs::symlink_metadata(&entry_path) else {
                continue;
            };
            if let Ok(modified) = entry_meta.modified() {
                latest = Some(match latest {
                    Some(prev) if prev >= modified => prev,
                    _ => modified,
                });
            }
            if entry_meta.file_type().is_symlink() {
                continue;
            }
            if entry_meta.is_dir() {
                stack.push(entry_path);
            } else if entry_meta.is_file() {
                total_bytes = total_bytes.saturating_add(entry_meta.len());
                file_count = file_count.saturating_add(1);
            }
        }
    }
    (total_bytes, file_count, latest)
}

fn is_safe_single_component(name: &str) -> bool {
    !name.is_empty()
        && name != "."
        && name != ".."
        && !name.contains('/')
        && !name.contains('\\')
        && !name.contains('\0')
}

/// Materializes and garbage-collects isolated per-(session, executor) runtime homes.
#[derive(Debug, Clone)]
pub struct RuntimeHomeManager {
    root_dir: PathBuf,
}

impl RuntimeHomeManager {
    pub fn new(root_dir: PathBuf) -> Self {
        Self { root_dir }
    }

    pub fn root_dir(&self) -> &Path {
        &self.root_dir
    }

    pub fn home_path(&self, session_key: &str, executor: &str) -> PathBuf {
        let digest = session_home_digest(session_key);
        self.root_dir.join(digest).join(sanitize_segment(executor))
    }

    /// Materialize the isolated runtime home directory tree, binding manifest, and
    /// state/hooks/journals subdirectories.
    pub fn materialize(
        &self,
        session_key: &str,
        executor: &str,
        target_id: &str,
    ) -> std::io::Result<PathBuf> {
        let home = self.home_path(session_key, executor);
        let state_dir = home.join("state");
        let hooks_dir = home.join("hooks");
        let journals_dir = home.join("journals");

        for dir in [&home, &state_dir, &hooks_dir, &journals_dir] {
            std::fs::create_dir_all(dir)?;
            restrict_dir_permissions(dir);
        }

        let binding_path = home.join("runtime-binding.json");
        let now = Utc::now();
        let created_at = std::fs::read_to_string(&binding_path)
            .ok()
            .and_then(|raw| serde_json::from_str::<RuntimeHomeBinding>(&raw).ok())
            .map(|b| b.created_at)
            .unwrap_or(now);

        let binding = RuntimeHomeBinding {
            version: 1,
            session_key: session_key.to_string(),
            owner_digest: session_home_digest(session_key),
            executor: executor.to_string(),
            target_id: target_id.to_string(),
            created_at,
            last_materialized_at: now,
        };
        let encoded = serde_json::to_string_pretty(&binding)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        write_private_file(&binding_path, encoded.as_bytes())?;

        Ok(home)
    }

    /// Write an atomic per-turn context file with `0600` permissions.
    pub fn write_turn_context(
        &self,
        runtime_home: &Path,
        doc: &TurnContextDocument,
    ) -> std::io::Result<PathBuf> {
        let path = runtime_home.join("turn-context.json");
        let tmp = runtime_home.join(format!(".turn-context-{}.tmp", Uuid::new_v4().simple()));
        let encoded = serde_json::to_string_pretty(doc)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        write_private_file(&tmp, encoded.as_bytes())?;
        std::fs::rename(&tmp, &path)?;
        Ok(path)
    }

    /// Enumerate all isolated runtime-home `<digest>` directories with recursive sizes,
    /// latest activity timestamps, and binding metadata.
    pub fn list_entries(&self) -> std::io::Result<Vec<RuntimeHomeDiskEntry>> {
        if !self.root_dir.exists() {
            return Ok(Vec::new());
        }
        let mut out = Vec::new();
        for entry in std::fs::read_dir(&self.root_dir)? {
            let entry = entry?;
            let path = entry.path();
            if !path.is_dir() {
                continue;
            }
            let digest = entry.file_name().to_string_lossy().to_string();
            let mut executors = Vec::new();
            let mut session_key: Option<String> = None;
            if let Ok(children) = std::fs::read_dir(&path) {
                for child in children.flatten() {
                    let child_path = child.path();
                    if !child_path.is_dir() {
                        continue;
                    }
                    let exec_name = child.file_name().to_string_lossy().to_string();
                    executors.push(exec_name);
                    if session_key.is_none() {
                        let binding_path = child_path.join("runtime-binding.json");
                        if let Ok(raw) = std::fs::read_to_string(&binding_path)
                            && let Ok(binding) = serde_json::from_str::<RuntimeHomeBinding>(&raw)
                        {
                            session_key = Some(binding.session_key);
                        }
                    }
                }
            }
            executors.sort();
            let (size_bytes, file_count, latest) = dir_size_and_latest_mtime(&path);
            let last_modified_at = latest.map(DateTime::<Utc>::from);
            out.push(RuntimeHomeDiskEntry {
                digest,
                path: path.to_string_lossy().to_string(),
                session_key,
                executors,
                size_bytes,
                file_count,
                last_modified_at,
            });
        }
        out.sort_by(|a, b| b.size_bytes.cmp(&a.size_bytes));
        Ok(out)
    }

    /// Safely remove a single `<digest>` directory if it is not protected by `active_digests`.
    /// Returns the freed byte count.
    pub fn remove_digest(&self, digest: &str, active_digests: &[String]) -> std::io::Result<u64> {
        if !is_safe_single_component(digest) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "invalid runtime home digest",
            ));
        }
        if active_digests.iter().any(|d| d == digest) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                "runtime home is currently active",
            ));
        }
        let path = self.root_dir.join(digest);
        let meta = std::fs::symlink_metadata(&path)?;
        if meta.file_type().is_symlink() || !meta.is_dir() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "runtime home target is not a directory",
            ));
        }
        let (size_bytes, _, _) = dir_size_and_latest_mtime(&path);
        std::fs::remove_dir_all(&path)?;
        Ok(size_bytes)
    }

    /// Remove stale runtime-home directories whose recursive latest modification time
    /// has not been touched within `ttl`. Active digests listed in `active_digests`
    /// are never deleted.
    pub fn gc_stale(&self, ttl: Duration, active_digests: &[String]) -> std::io::Result<usize> {
        if !self.root_dir.exists() {
            return Ok(0);
        }
        let now = SystemTime::now();
        let mut removed = 0usize;
        for entry in std::fs::read_dir(&self.root_dir)? {
            let entry = entry?;
            let path = entry.path();
            if !path.is_dir() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            if active_digests.iter().any(|d| d == &name) {
                continue;
            }
            let (_, _, latest_modified) = dir_size_and_latest_mtime(&path);
            let modified = latest_modified.unwrap_or(now);
            if now.duration_since(modified).unwrap_or_default() >= ttl
                && std::fs::remove_dir_all(&path).is_ok()
            {
                removed += 1;
            }
        }
        Ok(removed)
    }
}

/// Sanitize a Bot display name into a safe single directory component
/// (e.g. `"Assistant"`, `"Coder"`, `"My Bot"` -> `"My_Bot"`).
pub fn sanitize_bot_dir_name(raw: &str) -> String {
    let trimmed = raw.trim().trim_matches('.');
    if trimmed.is_empty() {
        return "Assistant".to_string();
    }
    let mut out = String::with_capacity(trimmed.len());
    for c in trimmed.chars() {
        if c == '/'
            || c == '\\'
            || c == ':'
            || c == '*'
            || c == '?'
            || c == '"'
            || c == '<'
            || c == '>'
            || c == '|'
            || c.is_control()
            || c.is_whitespace()
        {
            if !out.ends_with('_') {
                out.push('_');
            }
        } else {
            out.push(c);
        }
    }
    let cleaned = out.trim_matches(|c| c == '_' || c == '.');
    if cleaned.is_empty() || cleaned == "." || cleaned == ".." {
        "Assistant".to_string()
    } else {
        cleaned.to_string()
    }
}

/// Atomically allocate an isolated per-session workspace directory under
/// `<bot_root>/<SanitizedBotName>/Session<seq>-<yymmdd>-<hh_mm_ss>[_<offset>]/`.
pub fn allocate_bot_session_workspace(
    bot_root: &Path,
    bot_display_name: &str,
    session_seq: u64,
    now_local: DateTime<Local>,
) -> std::io::Result<PathBuf> {
    let bot_dir = bot_root.join(sanitize_bot_dir_name(bot_display_name));
    std::fs::create_dir_all(&bot_dir)?;
    restrict_dir_permissions(&bot_dir);

    let seq = session_seq.max(1);
    let ts = now_local.format("%y%m%d-%H_%M_%S").to_string();
    let base_name = format!("Session{seq}-{ts}");

    for offset in 0u32..10_000 {
        let dir_name = if offset == 0 {
            base_name.clone()
        } else {
            format!("{base_name}_{offset}")
        };
        let candidate = bot_dir.join(dir_name);
        match std::fs::create_dir(&candidate) {
            Ok(()) => {
                restrict_dir_permissions(&candidate);
                return Ok(candidate);
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }

    let fallback = bot_dir.join(format!("{base_name}_{}", &Uuid::new_v4().simple().to_string()[..8]));
    std::fs::create_dir_all(&fallback)?;
    restrict_dir_permissions(&fallback);
    Ok(fallback)
}

/// Remove a session workspace directory only when it resides strictly inside
/// `bot_root` and contains no files (so user artifacts are never silently deleted).
pub fn cleanup_empty_bot_session_workspace(bot_root: &Path, workspace: &Path) -> bool {
    let Ok(canonical_root) = std::fs::canonicalize(bot_root) else {
        return false;
    };
    let Ok(canonical_ws) = std::fs::canonicalize(workspace) else {
        return false;
    };
    if canonical_ws == canonical_root || !canonical_ws.starts_with(&canonical_root) {
        return false;
    }
    // Only remove leaf session folders (`<bot_root>/<Bot>/<Session...>`), never `<bot_root>/<Bot>`.
    if canonical_ws.parent() == Some(canonical_root.as_path()) {
        return false;
    }
    let Ok(mut entries) = std::fs::read_dir(&canonical_ws) else {
        return false;
    };
    if entries.next().is_some() {
        return false;
    }
    std::fs::remove_dir(&canonical_ws).is_ok()
}

pub fn write_private_file(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    std::fs::write(path, bytes)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_keys_isolate_channels_and_topics() {
        let k1 = SessionKey::feishu("default", "group", "oc_123", "om_001");
        let k2 = SessionKey::feishu("default", "group", "oc_123", "om_002");
        assert_ne!(k1, k2);
        assert_ne!(session_home_digest(&k1), session_home_digest(&k2));

        let w1 = SessionKey::wechat_claw("bot1", "u1", "s1");
        let w2 = SessionKey::wechat_claw("bot1", "u1", "s2");
        assert_ne!(w1, w2);
    }

    #[test]
    fn runtime_home_materializes_and_writes_turn_context() {
        let tmp = std::env::temp_dir().join(format!("sa-iso-test-{}", Uuid::new_v4().simple()));
        let mgr = RuntimeHomeManager::new(tmp.clone());
        let key = SessionKey::mac_client("conv-42");
        let home = mgr.materialize(&key, "codex", "local").unwrap();
        assert!(home.join("runtime-binding.json").exists());
        assert!(home.join("state").is_dir());

        let lease = WorkerLease::mint("disp-1", "sess-1", 1);
        let ctx = TurnContextDocument {
            version: 1,
            session_id: "sess-1".into(),
            session_key: key.clone(),
            dispatch_id: "disp-1".into(),
            attempt: 1,
            target_id: "local".into(),
            target_name: "local".into(),
            executor: "codex".into(),
            socket_path: "/tmp/test.sock".into(),
            lease_token: lease.token.clone(),
            issued_at: Utc::now(),
        };
        let ctx_path = mgr.write_turn_context(&home, &ctx).unwrap();
        let parsed: TurnContextDocument =
            serde_json::from_str(&std::fs::read_to_string(ctx_path).unwrap()).unwrap();
        assert_eq!(parsed.dispatch_id, "disp-1");
        assert_eq!(hash_lease_token(&parsed.lease_token), lease.token_hash);

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn bot_session_workspace_isolates_and_deduplicates_collisions() {
        use chrono::TimeZone;
        let tmp = std::env::temp_dir().join(format!("adeck-bot-ws-test-{}", Uuid::new_v4().simple()));
        let bot_root = tmp.join("bot");
        let fixed_time = Local.with_ymd_and_hms(2026, 12, 26, 14, 8, 49).single().unwrap();

        let ws1 = allocate_bot_session_workspace(&bot_root, "Assistant", 1, fixed_time).unwrap();
        assert_eq!(ws1, bot_root.join("Assistant").join("Session1-261226-14_08_49"));
        assert!(ws1.is_dir());

        // Same sequence + same timestamp must append `_1`, `_2` dedup suffixes atomically.
        let ws1_dup = allocate_bot_session_workspace(&bot_root, "Assistant", 1, fixed_time).unwrap();
        assert_eq!(ws1_dup, bot_root.join("Assistant").join("Session1-261226-14_08_49_1"));
        let ws1_dup2 = allocate_bot_session_workspace(&bot_root, "Assistant", 1, fixed_time).unwrap();
        assert_eq!(ws1_dup2, bot_root.join("Assistant").join("Session1-261226-14_08_49_2"));

        // Distinct bot name sanitization prevents traversal.
        let ws_custom = allocate_bot_session_workspace(&bot_root, "../My / Bot:1", 2, fixed_time).unwrap();
        assert_eq!(ws_custom, bot_root.join("My_Bot_1").join("Session2-261226-14_08_49"));

        // Non-empty session workspace must not be deleted on cleanup; empty one is removed.
        std::fs::write(ws1.join("notes.txt"), b"keep").unwrap();
        assert!(!cleanup_empty_bot_session_workspace(&bot_root, &ws1));
        assert!(ws1.exists());
        assert!(cleanup_empty_bot_session_workspace(&bot_root, &ws1_dup));
        assert!(!ws1_dup.exists());

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn runtime_home_list_and_remove_protect_active_and_traversal() {
        let tmp = std::env::temp_dir().join(format!("adeck-rh-gc-test-{}", Uuid::new_v4().simple()));
        let mgr = RuntimeHomeManager::new(tmp.clone());
        let h_active = mgr.materialize("cli:active", "claude", "local").unwrap();
        let h_idle = mgr.materialize("cli:idle", "claude", "local").unwrap();
        std::fs::write(h_active.join("state").join("a.jsonl"), vec![b'a'; 128]).unwrap();
        std::fs::write(h_idle.join("state").join("b.jsonl"), vec![b'b'; 256]).unwrap();

        let entries = mgr.list_entries().unwrap();
        assert_eq!(entries.len(), 2);
        let active_digest = session_home_digest("cli:active");
        let idle_digest = session_home_digest("cli:idle");
        assert!(entries.iter().any(|e| e.digest == idle_digest && e.session_key.as_deref() == Some("cli:idle")));

        assert!(mgr.remove_digest("../escape", &[]).is_err());
        assert!(mgr.remove_digest(&active_digest, std::slice::from_ref(&active_digest)).is_err());
        let freed = mgr.remove_digest(&idle_digest, std::slice::from_ref(&active_digest)).unwrap();
        assert!(freed >= 256);
        assert_eq!(mgr.list_entries().unwrap().len(), 1);

        // Active digest is never removed even with zero TTL.
        assert_eq!(mgr.gc_stale(Duration::from_secs(0), std::slice::from_ref(&active_digest)).unwrap(), 0);
        assert_eq!(mgr.list_entries().unwrap().len(), 1);
        assert_eq!(mgr.gc_stale(Duration::from_secs(0), &[]).unwrap(), 1);
        assert!(mgr.list_entries().unwrap().is_empty());

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
