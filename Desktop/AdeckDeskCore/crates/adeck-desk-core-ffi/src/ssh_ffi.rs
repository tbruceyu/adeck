//! C99 ABI exports for SSH config parsing, SSH invocation identity & clone
//! command building, remote prompt directory parsing, and remote workspace
//! parsing/cache layout.

use std::collections::HashMap;
use std::ffi::{c_char, c_void};
use std::path::Path;

use adeck_desk_core::{
    SshConnectionIdentity, apply_remote_directory, environment_prefix_tokens,
    is_generated_remote_cd_command, load_default_ssh_config, normalize_remote_path,
    parse_agent_session_list, parse_directory_listing, parse_installed_agent_clis,
    parse_remote_prompt_directory, parse_ssh_config_contents, parse_ssh_config_file,
    parse_ssh_invocation, parse_wrapper_invocation, remote_cache_relative_path, remote_cd_command,
    stripping_ghostty_forwarded_env_options, wrapper_flags,
};

use crate::{cstr_to_str, into_c_string};

fn parse_string_vec_json(ptr: *const c_char) -> Option<Vec<String>> {
    let raw = cstr_to_str(ptr)?;
    serde_json::from_str::<Vec<String>>(raw).ok()
}

fn parse_string_map_json(ptr: *const c_char) -> Option<HashMap<String, String>> {
    let raw = cstr_to_str(ptr)?;
    serde_json::from_str::<HashMap<String, String>>(raw).ok()
}

// MARK: - OpenSSH Config Parser

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_config_load_default_json(
    home_dir_or_null: *const c_char,
) -> *mut c_char {
    let home = cstr_to_str(home_dir_or_null).map(Path::new);
    let entries = load_default_ssh_config(home);
    into_c_string(serde_json::to_string(&entries).unwrap_or_else(|_| "[]".to_string()))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_config_parse_file_json(
    path: *const c_char,
    ssh_dir_or_null: *const c_char,
) -> *mut c_char {
    let Some(p) = cstr_to_str(path) else {
        return into_c_string("[]");
    };
    let ssh_dir = cstr_to_str(ssh_dir_or_null).map(Path::new);
    let entries = parse_ssh_config_file(Path::new(p), ssh_dir);
    into_c_string(serde_json::to_string(&entries).unwrap_or_else(|_| "[]".to_string()))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_config_parse_contents_json(
    contents: *const c_char,
) -> *mut c_char {
    let Some(text) = cstr_to_str(contents) else {
        return into_c_string("[]");
    };
    let entries = parse_ssh_config_contents(text);
    into_c_string(serde_json::to_string(&entries).unwrap_or_else(|_| "[]".to_string()))
}

// MARK: - SSH Connection Identity, Prompt Parser & Clone Command Builder

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_identity_parse_json(
    args_json: *const c_char,
) -> *mut c_char {
    let Some(args) = parse_string_vec_json(args_json) else {
        return std::ptr::null_mut();
    };
    match SshConnectionIdentity::parse(&args) {
        Some(id) => into_c_string(serde_json::to_string(&id).unwrap_or_default()),
        None => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_identity_parse_wrapper_json(
    args_json: *const c_char,
) -> *mut c_char {
    let Some(args) = parse_string_vec_json(args_json) else {
        return std::ptr::null_mut();
    };
    match SshConnectionIdentity::parse_wrapper(&args) {
        Some(id) => into_c_string(serde_json::to_string(&id).unwrap_or_default()),
        None => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_is_non_interactive_transport(
    args_json: *const c_char,
) -> bool {
    let Some(args) = parse_string_vec_json(args_json) else {
        return false;
    };
    SshConnectionIdentity::is_non_interactive_transport_invocation(&args)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_parse_prompt_directory(
    visible_text: *const c_char,
    endpoint_host: *const c_char,
    local_hostnames_json: *const c_char,
) -> *mut c_char {
    let (Some(text), Some(host)) = (cstr_to_str(visible_text), cstr_to_str(endpoint_host)) else {
        return std::ptr::null_mut();
    };
    let locals = parse_string_vec_json(local_hostnames_json).unwrap_or_default();
    match parse_remote_prompt_directory(text, host, &locals) {
        Some(dir) => into_c_string(dir),
        None => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_parse_invocation_json(
    ssh_args_json: *const c_char,
) -> *mut c_char {
    let Some(args) = parse_string_vec_json(ssh_args_json) else {
        return std::ptr::null_mut();
    };
    match parse_ssh_invocation(&args) {
        Some(parsed) => into_c_string(serde_json::to_string(&parsed).unwrap_or_default()),
        None => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_is_generated_remote_cd(command: *const c_char) -> bool {
    cstr_to_str(command).is_some_and(is_generated_remote_cd_command)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_remote_cd_command(
    remote_dir_or_null: *const c_char,
) -> *mut c_char {
    match remote_cd_command(cstr_to_str(remote_dir_or_null)) {
        Some(cmd) => into_c_string(cmd),
        None => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_apply_remote_directory_json(
    remote_dir_or_null: *const c_char,
    ssh_args_json: *const c_char,
) -> *mut c_char {
    let Some(args) = parse_string_vec_json(ssh_args_json) else {
        return std::ptr::null_mut();
    };
    match apply_remote_directory(cstr_to_str(remote_dir_or_null), &args) {
        Some(out) => into_c_string(serde_json::to_string(&out).unwrap_or_default()),
        None => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_parse_wrapper_invocation_json(
    args_json: *const c_char,
) -> *mut c_char {
    let Some(args) = parse_string_vec_json(args_json) else {
        return std::ptr::null_mut();
    };
    match parse_wrapper_invocation(&args) {
        Some(parsed) => into_c_string(serde_json::to_string(&parsed).unwrap_or_default()),
        None => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_wrapper_flags_json(
    ssh_env: bool,
    ssh_terminfo: bool,
) -> *mut c_char {
    let flags = wrapper_flags(ssh_env, ssh_terminfo);
    into_c_string(serde_json::to_string(&flags).unwrap_or_else(|_| "[]".to_string()))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_strip_ghostty_env_json(
    ssh_args_json: *const c_char,
) -> *mut c_char {
    let Some(args) = parse_string_vec_json(ssh_args_json) else {
        return into_c_string("[]");
    };
    let out = stripping_ghostty_forwarded_env_options(&args);
    into_c_string(serde_json::to_string(&out).unwrap_or_else(|_| "[]".to_string()))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_ssh_env_prefix_tokens_json(
    terminal_env_json: *const c_char,
    inherited_env_json: *const c_char,
) -> *mut c_char {
    let term_env = parse_string_map_json(terminal_env_json).unwrap_or_default();
    let inh_env = parse_string_map_json(inherited_env_json).unwrap_or_default();
    let out = environment_prefix_tokens(&term_env, &inh_env);
    into_c_string(serde_json::to_string(&out).unwrap_or_else(|_| "[]".to_string()))
}

// MARK: - Remote Workspace Parsers & Cache Layout

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_remote_normalize_path(raw: *const c_char) -> *mut c_char {
    into_c_string(normalize_remote_path(cstr_to_str(raw).unwrap_or("")))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_remote_cache_relative_path(
    category: *const c_char,
    host_key: *const c_char,
    remote_path: *const c_char,
    default_filename: *const c_char,
) -> *mut c_char {
    let cat = cstr_to_str(category).unwrap_or("remote-files");
    let host = cstr_to_str(host_key).unwrap_or("");
    let path = cstr_to_str(remote_path).unwrap_or("");
    let def = cstr_to_str(default_filename).unwrap_or("file");
    into_c_string(remote_cache_relative_path(cat, host, path, def))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_remote_parse_dir_listing_json(
    data: *const u8,
    len: usize,
) -> *mut c_char {
    let slice = if data.is_null() || len == 0 {
        &[][..]
    } else {
        unsafe { std::slice::from_raw_parts(data, len) }
    };
    let parsed = parse_directory_listing(slice);
    into_c_string(
        serde_json::to_string(&parsed)
            .unwrap_or_else(|_| "{\"entries\":[],\"truncated\":false}".to_string()),
    )
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_remote_parse_agent_sessions_json(
    data: *const u8,
    len: usize,
) -> *mut c_char {
    let slice = if data.is_null() || len == 0 {
        &[][..]
    } else {
        unsafe { std::slice::from_raw_parts(data, len) }
    };
    let parsed = parse_agent_session_list(slice);
    into_c_string(serde_json::to_string(&parsed).unwrap_or_else(|_| "[]".to_string()))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_remote_parse_installed_clis_json(
    data: *const u8,
    len: usize,
) -> *mut c_char {
    let slice = if data.is_null() || len == 0 {
        &[][..]
    } else {
        unsafe { std::slice::from_raw_parts(data, len) }
    };
    let parsed = parse_installed_agent_clis(slice);
    into_c_string(serde_json::to_string(&parsed).unwrap_or_else(|_| "[]".to_string()))
}

// Keep unused import guard clean if no c_void used directly here.
const _: Option<*mut c_void> = None;
