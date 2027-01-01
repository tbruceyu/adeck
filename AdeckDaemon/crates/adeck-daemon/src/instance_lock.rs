use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};

/// Process-scoped exclusive advisory file lock (`flock`) ensuring at most one
/// `adeck-daemon serve` process owns a given `data_dir` at a time.
///
/// The underlying lock file is intentionally kept on disk across restarts and
/// never unlinked on drop (unlinking a `flock`-locked file can allow two
/// processes to lock distinct inodes simultaneously). The OS kernel releases
/// the lock automatically on normal drop, crash, or `SIGKILL`.
#[derive(Debug)]
pub struct DaemonInstanceLock {
    _file: File,
    path: PathBuf,
}

impl DaemonInstanceLock {
    /// Attempt to acquire an exclusive non-blocking lock on `lock_path`.
    /// Fails immediately if another live `adeck-daemon` instance holds the lock.
    pub fn try_acquire(lock_path: &Path) -> Result<Self> {
        if let Some(parent) = lock_path.parent() {
            fs::create_dir_all(parent).with_context(|| {
                format!(
                    "failed to create parent directory for daemon lock {}",
                    lock_path.display()
                )
            })?;
        }

        let mut file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(lock_path)
            .with_context(|| format!("failed to open daemon lock {}", lock_path.display()))?;

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            use std::os::unix::io::AsRawFd;

            let _ = fs::set_permissions(lock_path, fs::Permissions::from_mode(0o600));
            let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
            if rc != 0 {
                let err = std::io::Error::last_os_error();
                let raw = err.raw_os_error();
                if err.kind() == std::io::ErrorKind::WouldBlock
                    || raw == Some(libc::EWOULDBLOCK)
                    || raw == Some(libc::EAGAIN)
                {
                    let holder_pid = read_lock_pid(&mut file);
                    match holder_pid {
                        Some(pid) => bail!(
                            "another adeck-daemon instance (pid {pid}) is already running for {} (lock {})",
                            lock_path
                                .parent()
                                .map(|p| p.display().to_string())
                                .unwrap_or_default(),
                            lock_path.display()
                        ),
                        None => bail!(
                            "another adeck-daemon instance is already running (lock {})",
                            lock_path.display()
                        ),
                    }
                }
                return Err(err).with_context(|| {
                    format!("failed to acquire exclusive lock {}", lock_path.display())
                });
            }
        }

        // Record holder PID for diagnostics (safe because we hold LOCK_EX).
        let _ = file.set_len(0);
        let _ = file.seek(SeekFrom::Start(0));
        let _ = writeln!(file, "{}", std::process::id());
        let _ = file.flush();

        Ok(Self {
            _file: file,
            path: lock_path.to_path_buf(),
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

#[cfg(unix)]
fn read_lock_pid(file: &mut File) -> Option<u32> {
    let mut contents = String::new();
    let _ = file.seek(SeekFrom::Start(0));
    if file.read_to_string(&mut contents).is_ok() {
        contents.trim().parse::<u32>().ok()
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use uuid::Uuid;

    #[test]
    fn exclusive_lock_blocks_second_holder_until_dropped() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-instance-lock-{}",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        let lock_path = tmp.join("adeck-daemon.lock");

        let first = DaemonInstanceLock::try_acquire(&lock_path).expect("first lock succeeds");
        assert_eq!(first.path(), lock_path.as_path());

        let second = DaemonInstanceLock::try_acquire(&lock_path);
        assert!(second.is_err(), "second lock must fail while first is held");
        let err_msg = second.unwrap_err().to_string();
        assert!(
            err_msg.contains("already running")
                && err_msg.contains(&std::process::id().to_string()),
            "unexpected error message: {err_msg}"
        );

        drop(first);

        let third = DaemonInstanceLock::try_acquire(&lock_path)
            .expect("lock succeeds immediately after first holder drops");
        drop(third);

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn distinct_data_dirs_can_acquire_locks_independently() {
        let base = std::env::temp_dir().join(format!(
            "adeck-instance-lock-multi-{}",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        let lock_a = base.join("a").join("adeck-daemon.lock");
        let lock_b = base.join("b").join("adeck-daemon.lock");

        let guard_a = DaemonInstanceLock::try_acquire(&lock_a).expect("lock A succeeds");
        let guard_b = DaemonInstanceLock::try_acquire(&lock_b).expect("lock B succeeds");

        drop(guard_a);
        drop(guard_b);
        let _ = fs::remove_dir_all(&base);
    }
}
