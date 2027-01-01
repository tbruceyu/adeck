//! Native cross-platform process argv inspection for local CLI Agent identity resolution.
//!
//! Uses `sysctl(KERN_PROCARGS2)` on macOS and `/proc/<pid>/cmdline` + `/proc/<pid>/exe`
//! on Linux (zero subprocess spawning, bounded buffer sizes) and feeds directly into
//! `crate::launch_flags::extract` to recover `--resume <id>` / `--continue` directives
//! for live local Agent processes that have not yet emitted a post-restart hook event.

use crate::launch_flags::{self, ExtractedAgentInvocation};

#[cfg(target_os = "macos")]
const MAX_PROCARGS_BYTES: usize = 256 * 1024;

/// Reads `(executable_path, argv)` for a live local process `pid`.
/// Returns `None` if the process does not exist, is inaccessible, or is unsupported.
pub fn read_process_argv(pid: u32) -> Option<(Option<String>, Vec<String>)> {
    if pid == 0 {
        return None;
    }
    #[cfg(target_os = "macos")]
    {
        read_macos_procargs2(pid)
    }
    #[cfg(target_os = "linux")]
    {
        read_linux_proc_cmdline(pid)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = pid;
        None
    }
}

/// Extracts a resumable CLI Agent invocation (`agent_id`, `session_id_from_argv`,
/// `resumes_latest_session`, etc.) from a live local `pid`.
pub fn extract_invocation_for_pid(pid: u32) -> Option<ExtractedAgentInvocation> {
    let (exec_path, argv) = read_process_argv(pid)?;
    if argv.is_empty() && exec_path.is_none() {
        return None;
    }
    launch_flags::extract_from_argv(exec_path.as_deref(), &argv)
}

/// Parses a raw macOS `KERN_PROCARGS2` buffer into `(executable_path, argv)`.
///
/// Layout on macOS (XNU `bsd/kern/kern_sysctl.c`):
/// - `[0..4]`: `argc` (`i32` native endian)
/// - `exec_path`: NUL-terminated executable path string
/// - padding: one or more NUL bytes aligning to pointer boundary
/// - `argv[0] .. argv[argc - 1]`: `argc` NUL-terminated strings
/// - followed by `envp` (ignored)
pub fn parse_kern_procargs2(buf: &[u8]) -> Option<(Option<String>, Vec<String>)> {
    if buf.len() < 4 {
        return None;
    }
    let argc = i32::from_ne_bytes([buf[0], buf[1], buf[2], buf[3]]);
    if argc <= 0 || argc > 4_096 {
        return None;
    }
    let argc = argc as usize;

    let mut pos = 4usize;
    let exec_end = buf[pos..].iter().position(|&b| b == 0)?;
    let exec_bytes = &buf[pos..pos + exec_end];
    let exec_path = if exec_bytes.is_empty() {
        None
    } else {
        Some(String::from_utf8_lossy(exec_bytes).into_owned())
    };
    pos += exec_end;

    // Skip all NUL padding bytes between `exec_path` and `argv[0]`.
    while pos < buf.len() && buf[pos] == 0 {
        pos += 1;
    }

    let mut argv = Vec::with_capacity(argc.min(64));
    for _ in 0..argc {
        if pos >= buf.len() {
            break;
        }
        let rel_end = buf[pos..]
            .iter()
            .position(|&b| b == 0)
            .unwrap_or(buf.len() - pos);
        let arg = String::from_utf8_lossy(&buf[pos..pos + rel_end]).into_owned();
        argv.push(arg);
        pos += rel_end;
        if pos < buf.len() && buf[pos] == 0 {
            pos += 1;
        }
    }

    if exec_path.is_none() && argv.is_empty() {
        return None;
    }
    Some((exec_path, argv))
}

#[cfg(target_os = "macos")]
fn read_macos_procargs2(pid: u32) -> Option<(Option<String>, Vec<String>)> {
    let Ok(pid_i32) = i32::try_from(pid) else {
        return None;
    };
    let mut mib: [libc::c_int; 3] = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid_i32];

    // Query required size first; fall back to bounded default if kernel reports 0.
    let mut size: libc::size_t = 0;
    let rc_size = unsafe {
        libc::sysctl(
            mib.as_mut_ptr(),
            mib.len() as libc::c_uint,
            std::ptr::null_mut(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    };
    if rc_size != 0 || size == 0 {
        size = 32 * 1024;
    }
    let alloc_len = size.clamp(1024, MAX_PROCARGS_BYTES);
    let mut buf = vec![0u8; alloc_len];
    let mut actual_len = alloc_len;

    let rc = unsafe {
        libc::sysctl(
            mib.as_mut_ptr(),
            mib.len() as libc::c_uint,
            buf.as_mut_ptr() as *mut libc::c_void,
            &mut actual_len,
            std::ptr::null_mut(),
            0,
        )
    };
    if rc != 0 || actual_len < 4 {
        return None;
    }
    buf.truncate(actual_len);
    parse_kern_procargs2(&buf)
}

#[cfg(target_os = "linux")]
fn read_linux_proc_cmdline(pid: u32) -> Option<(Option<String>, Vec<String>)> {
    let raw = std::fs::read(format!("/proc/{pid}/cmdline")).ok()?;
    let mut argv: Vec<String> = raw
        .split(|&b| b == 0)
        .filter(|s| !s.is_empty())
        .map(|s| String::from_utf8_lossy(s).into_owned())
        .collect();
    let exec_path = std::fs::read_link(format!("/proc/{pid}/exe"))
        .ok()
        .map(|p| p.to_string_lossy().into_owned());
    if argv.is_empty() && exec_path.is_none() {
        return None;
    }
    if argv.is_empty() {
        if let Some(ref exe) = exec_path {
            argv.push(exe.clone());
        }
    }
    Some((exec_path, argv))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_macos_kern_procargs2_layout_and_extracts_agy_resume() {
        let mut raw = Vec::new();
        let argc: i32 = 4;
        raw.extend_from_slice(&argc.to_ne_bytes());
        raw.extend_from_slice(b"/Users/dev/.local/bin/agy\0\0\0\0");
        raw.extend_from_slice(b"agy\0");
        raw.extend_from_slice(b"--resume\0");
        raw.extend_from_slice(b"8f805087-da4b-4e30-b4fc-8baceeb51e21\0");
        raw.extend_from_slice(b"--dangerously-skip-permissions\0");
        raw.extend_from_slice(b"PATH=/usr/bin\0");

        let (exec_path, argv) = parse_kern_procargs2(&raw).expect("parsed procargs2");
        assert_eq!(exec_path.as_deref(), Some("/Users/dev/.local/bin/agy"));
        assert_eq!(
            argv,
            vec![
                "agy",
                "--resume",
                "8f805087-da4b-4e30-b4fc-8baceeb51e21",
                "--dangerously-skip-permissions",
            ]
        );

        let inv = launch_flags::extract_from_argv(exec_path.as_deref(), &argv).expect("extracted agy");
        assert_eq!(inv.agent_id, "agy");
        assert_eq!(
            inv.session_id_from_argv.as_deref(),
            Some("8f805087-da4b-4e30-b4fc-8baceeb51e21")
        );
        assert!(!inv.resumes_latest_session);
    }

    #[test]
    fn reads_current_process_argv_natively() {
        let pid = std::process::id();
        let (exec_path, argv) = read_process_argv(pid).expect("read own process argv");
        assert!(exec_path.is_some() || !argv.is_empty());
        assert!(!argv.is_empty());
    }
}
