use std::collections::HashSet;
use std::path::Path;

/// Kernel-verified Unix Domain Socket peer identity.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PeerCredentials {
    pub pid: i32,
    pub uid: u32,
}

/// Returns whether `executable_path` refers to an OpenSSH client binary (`ssh` / `ssh.exe`).
pub fn is_ssh_client_executable(path: Option<&str>) -> bool {
    let Some(path) = path else { return false };
    let Some(name) = Path::new(path).file_name().and_then(|s| s.to_str()) else {
        return false;
    };
    let lower = name.to_ascii_lowercase();
    lower == "ssh" || lower == "ssh.exe"
}

/// Walks up `ppid` from `pid` (up to `max_depth` hops), returning the ancestor
/// chain including `pid` itself.
pub fn ancestor_pid_chain(start_pid: i32, max_depth: usize) -> Vec<i32> {
    let mut chain = Vec::new();
    let mut cur = start_pid;
    let mut seen = HashSet::new();
    for _ in 0..max_depth {
        if cur <= 1 || !seen.insert(cur) {
            break;
        }
        chain.push(cur);
        match parent_pid(cur) {
            Some(ppid) if ppid != cur => cur = ppid,
            _ => break,
        }
    }
    chain
}

pub fn has_ancestor(pid: i32, ancestor_pid: i32, max_depth: usize) -> bool {
    ancestor_pid_chain(pid, max_depth).contains(&ancestor_pid)
}

#[cfg(target_os = "macos")]
mod platform {
    use super::PeerCredentials;
    use std::ffi::CStr;
    use std::os::unix::io::RawFd;

    const SOL_LOCAL: libc::c_int = 0;
    const LOCAL_PEERPID: libc::c_int = 0x002;
    const PROC_PIDTBSDINFO: libc::c_int = 3;
    const PROC_PIDPATHINFO_MAXSIZE: usize = 4096;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct ProcBsdInfo {
        pbi_flags: u32,
        pbi_status: u32,
        pbi_xstatus: u32,
        pbi_pid: u32,
        pbi_ppid: u32,
        pbi_uid: libc::uid_t,
        pbi_gid: libc::gid_t,
        pbi_ruid: libc::uid_t,
        pbi_rgid: libc::gid_t,
        pbi_svuid: libc::uid_t,
        pbi_svgid: libc::gid_t,
        rfu_1: u32,
        pbi_comm: [libc::c_char; 16],
        pbi_name: [libc::c_char; 32],
        pbi_nfiles: u32,
        pbi_pgid: u32,
        pbi_pjobc: u32,
        e_tdev: u32,
        e_tpgid: u32,
        pbi_nice: i32,
        pbi_start_tvsec: u64,
        pbi_start_tvusec: u64,
    }

    unsafe extern "C" {
        fn proc_pidpath(pid: libc::c_int, buffer: *mut libc::c_void, buffersize: u32) -> libc::c_int;
        fn proc_pidinfo(
            pid: libc::c_int,
            flavor: libc::c_int,
            arg: u64,
            buffer: *mut libc::c_void,
            buffersize: libc::c_int,
        ) -> libc::c_int;
    }

    pub fn peer_credentials(fd: RawFd) -> Option<PeerCredentials> {
        let mut euid: libc::uid_t = 0;
        let mut egid: libc::gid_t = 0;
        if unsafe { libc::getpeereid(fd, &mut euid, &mut egid) } != 0 {
            return None;
        }
        let mut pid: libc::pid_t = 0;
        let mut len = std::mem::size_of::<libc::pid_t>() as libc::socklen_t;
        let rc = unsafe {
            libc::getsockopt(
                fd,
                SOL_LOCAL,
                LOCAL_PEERPID,
                (&mut pid as *mut libc::pid_t).cast::<libc::c_void>(),
                &mut len,
            )
        };
        if rc != 0 || pid <= 0 {
            return None;
        }
        Some(PeerCredentials {
            pid,
            uid: euid as u32,
        })
    }

    pub fn current_uid() -> u32 {
        unsafe { libc::getuid() as u32 }
    }

    pub fn executable_path(pid: i32) -> Option<String> {
        if pid <= 0 {
            return None;
        }
        let mut buf = vec![0u8; PROC_PIDPATHINFO_MAXSIZE];
        let len = unsafe {
            proc_pidpath(
                pid,
                buf.as_mut_ptr().cast::<libc::c_void>(),
                buf.len() as u32,
            )
        };
        if len <= 0 {
            return None;
        }
        let cstr = CStr::from_bytes_until_nul(&buf).ok()?;
        cstr.to_str().ok().map(ToOwned::to_owned)
    }

    pub fn parent_pid(pid: i32) -> Option<i32> {
        if pid <= 0 {
            return None;
        }
        let mut info: ProcBsdInfo = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of::<ProcBsdInfo>() as libc::c_int;
        let rc = unsafe {
            proc_pidinfo(
                pid,
                PROC_PIDTBSDINFO,
                0,
                (&mut info as *mut ProcBsdInfo).cast::<libc::c_void>(),
                size,
            )
        };
        if rc == size {
            Some(info.pbi_ppid as i32)
        } else {
            None
        }
    }
}

#[cfg(target_os = "linux")]
mod platform {
    use super::PeerCredentials;
    use std::os::unix::io::RawFd;

    pub fn peer_credentials(fd: RawFd) -> Option<PeerCredentials> {
        let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
        let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
        let rc = unsafe {
            libc::getsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_PEERCRED,
                (&mut cred as *mut libc::ucred).cast::<libc::c_void>(),
                &mut len,
            )
        };
        if rc != 0 || cred.pid <= 0 {
            return None;
        }
        Some(PeerCredentials {
            pid: cred.pid,
            uid: cred.uid,
        })
    }

    pub fn current_uid() -> u32 {
        unsafe { libc::getuid() as u32 }
    }

    pub fn executable_path(pid: i32) -> Option<String> {
        if pid <= 0 {
            return None;
        }
        std::fs::read_link(format!("/proc/{pid}/exe"))
            .ok()
            .and_then(|p| p.to_str().map(ToOwned::to_owned))
    }

    pub fn parent_pid(pid: i32) -> Option<i32> {
        if pid <= 0 {
            return None;
        }
        let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        let rparen = stat.rfind(')')?;
        let rest = stat.get(rparen + 2..)?;
        // Fields after ") ": state(0) ppid(1) ...
        rest.split_whitespace().nth(1)?.parse::<i32>().ok()
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
mod platform {
    use super::PeerCredentials;

    #[cfg(unix)]
    pub fn peer_credentials(_fd: std::os::unix::io::RawFd) -> Option<PeerCredentials> {
        None
    }

    pub fn current_uid() -> u32 {
        0
    }

    pub fn executable_path(_pid: i32) -> Option<String> {
        None
    }

    pub fn parent_pid(_pid: i32) -> Option<i32> {
        None
    }
}

#[cfg(unix)]
pub use platform::peer_credentials;
pub use platform::{current_uid, executable_path, parent_pid};
