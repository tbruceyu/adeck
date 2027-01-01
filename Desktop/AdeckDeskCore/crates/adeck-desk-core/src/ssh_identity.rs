//! Cross-platform OpenSSH invocation identity parser, remote shell prompt
//! directory extractor, and interactive SSH clone-command builder.

use crate::protocol::shell_quote_posix;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};

const VALUE_OPTIONS: &str = "BbcDEeFIiJLlmOopQRSWw";
const GENERATED_CD_PREFIX: &str = "cd -- ";
const GENERATED_CD_SUFFIX: &str = " 2>/dev/null; exec \"$SHELL\" -l";
const OPTIONAL_FORWARDED_ENV_KEYS: &[&str] = &[
    "COLORTERM",
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
    "TERM_PROGRAM",
    "TERM_PROGRAM_VERSION",
];
const GHOSTTY_INJECTED_SEND_ENV_VALUES: &[&str] =
    &["COLORTERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION"];

/// Endpoint metadata extracted from a local SSH client's argv without
/// resolving SSH config or contacting the remote host.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SshConnectionIdentity {
    pub host: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub user: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub port: Option<u16>,
}

impl SshConnectionIdentity {
    pub fn group_label(&self) -> String {
        let hostname = if self.host.contains(':') {
            format!("[{}]", self.host)
        } else {
            self.host.clone()
        };
        let mut out = String::new();
        if let Some(ref u) = self.user {
            out.push_str(u);
            out.push('@');
        }
        out.push_str(&hostname);
        if let Some(p) = self.port {
            out.push(':');
            out.push_str(&p.to_string());
        }
        out
    }

    pub fn parse(arguments: &[String]) -> Option<Self> {
        if arguments.len() <= 1 {
            return None;
        }
        let mut user: Option<String> = None;
        let mut port: Option<u16> = None;
        let mut hostname: Option<String> = None;
        let mut index = 1usize;

        while index < arguments.len() {
            let argument = &arguments[index];
            if argument == "--" {
                index += 1;
                break;
            }
            if !argument.starts_with('-') || argument == "-" {
                break;
            }
            let flags: Vec<char> = argument[1..].chars().collect();
            for (offset, &flag) in flags.iter().enumerate() {
                if matches!(flag, 'W' | 'G' | 'Q' | 'V' | 'O' | 'N' | 's') {
                    return None;
                }
                if !VALUE_OPTIONS.contains(flag) {
                    continue;
                }
                let attached: String = flags[offset + 1..].iter().collect();
                let value = if attached.is_empty() {
                    index += 1;
                    if index >= arguments.len() {
                        return None;
                    }
                    arguments[index].clone()
                } else {
                    attached
                };
                match flag {
                    'l' => {
                        if user.is_none() {
                            user = Some(value);
                        }
                    }
                    'p' => {
                        let parsed = parse_port(&value)?;
                        if port.is_none() {
                            port = Some(parsed);
                        }
                    }
                    'o' => {
                        if let Some((key, val)) = split_ssh_option(&value) {
                            match key.as_str() {
                                "user" if user.is_none() => user = Some(val.to_string()),
                                "hostname" if hostname.is_none() => {
                                    hostname = Some(val.to_string())
                                }
                                "port" if port.is_none() => {
                                    port = Some(parse_port(val)?);
                                }
                                _ => {}
                            }
                        }
                    }
                    _ => {}
                }
                break;
            }
            index += 1;
        }

        if index >= arguments.len() {
            return None;
        }
        let remote_arguments = &arguments[index + 1..];
        if is_non_interactive_transport_command(remote_arguments) {
            return None;
        }

        let destination = &arguments[index];
        let mut host: String;
        if let Some(after_scheme) = destination.strip_prefix("ssh://") {
            let (uri_user, uri_host, uri_port) = parse_ssh_uri_authority(after_scheme)?;
            host = uri_host;
            if let Some(u) = uri_user {
                user = Some(u);
            }
            if let Some(p) = uri_port {
                port = Some(p);
            }
        } else if let Some(at) = destination.rfind('@') {
            user = Some(destination[..at].to_string());
            host = destination[at + 1..].to_string();
        } else {
            host = destination.clone();
        }

        host = hostname.unwrap_or(host).to_ascii_lowercase();
        if host.starts_with('[') && host.ends_with(']') && host.len() >= 2 {
            host = host[1..host.len() - 1].to_string();
        }
        while host.ends_with('.') {
            host.pop();
        }

        if !is_safe_component(&host) || host.starts_with('-') {
            return None;
        }
        if let Some(ref u) = user
            && (!is_safe_component(u) || u.contains(':'))
        {
            return None;
        }
        let normalized_port = match port {
            Some(22) => None,
            Some(0) => return None,
            other => other,
        };
        Some(Self {
            host,
            user,
            port: normalized_port,
        })
    }

    /// Extracts the underlying SSH destination from an Adeck/Ghostty `+ssh` wrapper argv.
    pub fn parse_wrapper(arguments: &[String]) -> Option<Self> {
        if arguments.len() <= 2 || arguments[1] != "+ssh" {
            return None;
        }
        let mut index = 2usize;
        while index < arguments.len() {
            let arg = &arguments[index];
            if arg == "--help" {
                return None;
            }
            if arg == "--" {
                index += 1;
                break;
            }
            if !arg.starts_with("--") {
                break;
            }
            index += 1;
        }
        if index >= arguments.len() {
            return None;
        }
        let mut synth = Vec::with_capacity(arguments.len() - index + 1);
        synth.push("ssh".to_string());
        synth.extend_from_slice(&arguments[index..]);
        Self::parse(&synth)
    }

    /// Recognizes non-interactive transport commands invoked over SSH by local tools
    /// (`git fetch`/`push`/`clone`, `scp`, `rsync`, `sftp`, `hg`, `svn`, `borg`).
    pub fn is_non_interactive_transport_invocation(arguments: &[String]) -> bool {
        if arguments.len() <= 1 {
            return false;
        }
        let mut index = 1usize;
        while index < arguments.len() {
            let arg = &arguments[index];
            if arg == "--" {
                index += 1;
                break;
            }
            if !arg.starts_with('-') || arg == "-" {
                break;
            }
            let flags: Vec<char> = arg[1..].chars().collect();
            for (offset, &flag) in flags.iter().enumerate() {
                if matches!(flag, 'N' | 's') {
                    return true;
                }
                if !VALUE_OPTIONS.contains(flag) {
                    continue;
                }
                if offset + 1 >= flags.len() {
                    index += 1;
                    if index >= arguments.len() {
                        return false;
                    }
                }
                break;
            }
            index += 1;
        }
        if index >= arguments.len() {
            return false;
        }
        is_non_interactive_transport_command(&arguments[index + 1..])
    }
}

fn parse_port(raw: &str) -> Option<u16> {
    let parsed: u16 = raw.parse().ok()?;
    if parsed >= 1 { Some(parsed) } else { None }
}

fn split_ssh_option(value: &str) -> Option<(String, &str)> {
    let idx = value
        .char_indices()
        .find(|(_, ch)| *ch == '=' || ch.is_whitespace())
        .map(|(i, _)| i)?;
    let key = value[..idx].to_ascii_lowercase();
    let rest = value[idx + 1..].trim();
    if key.is_empty() {
        return None;
    }
    Some((key, rest))
}

fn parse_ssh_uri_authority(after_scheme: &str) -> Option<(Option<String>, String, Option<u16>)> {
    // Strip optional path/query/fragment (`/` or `?` or `#`).
    let authority = after_scheme
        .split(['/', '?', '#'])
        .next()
        .unwrap_or("");
    if authority.is_empty() {
        return None;
    }
    let (user_part, host_port) = match authority.rfind('@') {
        Some(at) => (Some(&authority[..at]), &authority[at + 1..]),
        None => (None, authority),
    };
    if let Some(u) = user_part
        && (u.is_empty() || u.contains(':'))
    {
        // Reject `ssh://user:password@host` (embedded password) or empty user.
        return None;
    }
    let (host, port) = if let Some(after_open) = host_port.strip_prefix('[') {
        let close = after_open.find(']')?;
        let ipv6 = &after_open[..close];
        let tail = &after_open[close + 1..];
        let parsed_port = if tail.is_empty() {
            None
        } else if let Some(p_str) = tail.strip_prefix(':') {
            Some(parse_port(p_str)?)
        } else {
            return None;
        };
        (ipv6.to_string(), parsed_port)
    } else if let Some(colon) = host_port.rfind(':') {
        let h = &host_port[..colon];
        let p = parse_port(&host_port[colon + 1..])?;
        (h.to_string(), Some(p))
    } else {
        (host_port.to_string(), None)
    };
    if host.is_empty() {
        return None;
    }
    Some((user_part.map(str::to_string), host, port))
}

fn is_safe_component(value: &str) -> bool {
    !value.is_empty()
        && !value.chars().any(|c| c.is_whitespace() || c.is_control())
}

fn contains_control_chars(value: &str) -> bool {
    value.chars().any(|c| c.is_control())
}

fn is_non_interactive_transport_command(remote_arguments: &[String]) -> bool {
    if remote_arguments.is_empty() {
        return false;
    }
    let mut tokens: Vec<String> = Vec::new();
    for arg in remote_arguments {
        for raw_tok in arg.split_whitespace() {
            let trimmed = raw_tok.trim_matches(|c| c == '\'' || c == '"');
            if !trimmed.is_empty() {
                tokens.push(trimmed.to_string());
            }
        }
    }
    let Some(raw_cmd) = tokens.first() else {
        return false;
    };
    let command = raw_cmd
        .rsplit('/')
        .next()
        .unwrap_or(raw_cmd)
        .to_ascii_lowercase();

    match command.as_str() {
        "git-upload-pack"
        | "git-receive-pack"
        | "git-upload-archive"
        | "git-lfs-authenticate"
        | "git-lfs-transfer"
        | "sftp-server"
        | "internal-sftp" => true,
        "git" => tokens.get(1).is_some_and(|sub| {
            matches!(
                sub.to_ascii_lowercase().as_str(),
                "upload-pack"
                    | "receive-pack"
                    | "upload-archive"
                    | "lfs-authenticate"
                    | "lfs-transfer"
            )
        }),
        "rsync" => tokens[1..].iter().any(|t| t == "--server"),
        "scp" => tokens[1..].iter().any(|t| {
            t.starts_with('-')
                && t != "--"
                && t[1..].chars().any(|c| c == 't' || c == 'f')
        }),
        "svnserve" => tokens[1..].iter().any(|t| t == "-t" || t == "--tunnel"),
        "hg" => {
            tokens[1..].iter().any(|t| t == "serve") && tokens[1..].iter().any(|t| t == "--stdio")
        }
        "borg" => tokens[1..].iter().any(|t| t == "serve"),
        _ => false,
    }
}

// MARK: - Remote Prompt Directory Parser

fn is_prompt_sigil(ch: char) -> bool {
    matches!(ch, '$' | '#' | '%' | '❯' | '➜' | '>')
}

fn is_two_line_sigil(ch: char) -> bool {
    matches!(ch, '$' | '%' | '❯' | '➜' | '>')
}

/// Extracts the most recent remote shell working directory from visible terminal
/// lines when a remote SSH host prints its prompt without emitting OSC 0/2 updates.
pub fn parse_remote_prompt_directory(
    visible_text: &str,
    endpoint_host: &str,
    local_hostnames: &[String],
) -> Option<String> {
    let lines: Vec<&str> = visible_text
        .split('\n')
        .map(|l| l.trim_end_matches('\r'))
        .collect();
    let local_set: HashSet<String> = local_hostnames
        .iter()
        .map(|h| normalized_hostname(h))
        .collect();
    let endpoint_is_local = local_set.contains(&normalized_hostname(endpoint_host));

    for idx in (0..lines.len()).rev() {
        let line = lines[idx];
        let next_line = lines.get(idx + 1).copied();
        let Some((host, path)) = parse_prompt_line(line, next_line) else {
            continue;
        };
        if local_set.contains(&normalized_hostname(&host)) && !endpoint_is_local {
            continue;
        }
        return Some(normalize_prompt_path(&path));
    }
    None
}

fn parse_prompt_line(line: &str, next_line: Option<&str>) -> Option<(String, String)> {
    let mut rest = line.trim_end_matches([' ', '\t']);
    if rest.is_empty() {
        return None;
    }
    // Strip optional environment prefixes like `(base) ` or `(venv) `.
    while let Some(after_open) = rest.strip_prefix('(') {
        let Some(close) = after_open.find(')') else {
            break;
        };
        if close == 0 {
            break;
        }
        let inner = &after_open[..close];
        if inner.chars().any(|c| c.is_whitespace()) {
            break;
        }
        rest = after_open[close + 1..].trim_start_matches([' ', '\t']);
    }
    if rest.is_empty() {
        return None;
    }
    if rest.starts_with('[') {
        parse_bracketed_prompt(rest, next_line)
    } else {
        parse_unbracketed_prompt(rest, next_line)
    }
}

fn parse_bracketed_prompt(rest: &str, next_line: Option<&str>) -> Option<(String, String)> {
    let close = rest.find(']')?;
    let inside = &rest[1..close];
    let after_bracket = rest[close + 1..].trim_start_matches([' ', '\t']);

    let has_sigil = if let Some(first) = after_bracket.chars().next() {
        let after_first = &after_bracket[first.len_utf8()..];
        is_prompt_sigil(first)
            && (after_first.is_empty()
                || after_first.chars().next().is_some_and(|c| c.is_whitespace()))
    } else {
        starts_with_continuation_sigil(next_line, inside.starts_with("root@"))
    };
    if !has_sigil {
        return None;
    }

    let at = inside.find('@')?;
    let user = &inside[..at];
    if !is_valid_user(user) {
        return None;
    }
    let after_at = &inside[at + 1..];
    let sep = after_at.find([' ', '\t', ':'])?;
    let host = &after_at[..sep];
    if !is_valid_host(host) {
        return None;
    }
    let raw_path = after_at[sep + 1..].trim_start_matches([' ', '\t']);
    let path = clean_prompt_path(raw_path.trim_end_matches([' ', '\t']), true)?;
    Some((host.to_string(), path))
}

fn parse_unbracketed_prompt(rest: &str, next_line: Option<&str>) -> Option<(String, String)> {
    let at = rest.find('@')?;
    let user = &rest[..at];
    if !is_valid_user(user) {
        return None;
    }
    let after_at = &rest[at + 1..];
    let host_end = after_at
        .char_indices()
        .find(|(_, ch)| !is_host_char(*ch))
        .map(|(i, _)| i)?;
    let host = &after_at[..host_end];
    if !is_valid_host(host) {
        return None;
    }
    let after_host = &after_at[host_end..];
    let first_delim = after_host.chars().next()?;
    if !matches!(first_delim, ':' | ' ' | '\t') {
        return None;
    }
    let candidate = after_host[first_delim.len_utf8()..].trim_start_matches([' ', '\t']);
    if candidate.is_empty() {
        return None;
    }
    let raw_path = if let Some(sigil_idx) = first_prompt_sigil_index(candidate) {
        &candidate[..sigil_idx]
    } else if starts_with_continuation_sigil(next_line, user == "root") {
        candidate
    } else {
        return None;
    };
    let path = clean_prompt_path(raw_path.trim_end_matches([' ', '\t']), false)?;
    Some((host.to_string(), path))
}

fn first_prompt_sigil_index(text: &str) -> Option<usize> {
    for (idx, ch) in text.char_indices() {
        if is_prompt_sigil(ch) {
            let next_str = &text[idx + ch.len_utf8()..];
            if next_str.is_empty() || next_str.chars().next().is_some_and(|c| c.is_whitespace()) {
                return Some(idx);
            }
        }
    }
    None
}

fn starts_with_continuation_sigil(next_line: Option<&str>, allow_root_hash: bool) -> bool {
    let Some(next) = next_line else { return false };
    let trimmed = next.trim_start_matches([' ', '\t']);
    let Some(first) = trimmed.chars().next() else {
        return false;
    };
    let allowed = is_two_line_sigil(first) || (allow_root_hash && first == '#');
    if !allowed {
        return false;
    }
    let after = &trimmed[first.len_utf8()..];
    after.is_empty() || after.chars().next().is_some_and(|c| c.is_whitespace())
}

fn clean_prompt_path(raw: &str, allow_basename: bool) -> Option<String> {
    let mut candidate = raw.trim_end_matches([' ', '\t']);
    if candidate.is_empty() {
        return None;
    }
    // Strip optional trailing git branch annotation like ` (main)` or `(main)`.
    if candidate.ends_with(')')
        && let Some(open) = candidate.rfind('(')
        && open > 0
    {
        let branch = &candidate[open + 1..candidate.len() - 1];
        let before = candidate[..open].trim_end_matches([' ', '\t']);
        if !branch.is_empty() && !branch.contains(')') && is_path_candidate(before, allow_basename)
        {
            candidate = before;
        }
    }
    if !is_path_candidate(candidate, allow_basename) {
        return None;
    }
    Some(candidate.to_string())
}

fn is_path_candidate(value: &str, allow_basename: bool) -> bool {
    if value.is_empty() || value.contains(':') || contains_control_chars(value) {
        return false;
    }
    if value == "~" || value.starts_with("~/") || value.starts_with('/') {
        return true;
    }
    if allow_basename {
        return !value.chars().any(|c| {
            c.is_whitespace() || matches!(c, '[' | ']' | '(' | ')' | '{' | '}' | '"' | '\'' | '`' | ';' | '&' | '|' | '<' | '>')
        });
    }
    false
}

fn is_valid_user(value: &str) -> bool {
    !value.is_empty()
        && value.chars().all(|c| {
            c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | '+')
        })
}

fn is_host_char(ch: char) -> bool {
    ch.is_ascii_alphanumeric() || matches!(ch, '.' | '_' | '-')
}

fn is_valid_host(value: &str) -> bool {
    !value.is_empty() && value.chars().all(is_host_char)
}

fn normalized_hostname(hostname: &str) -> String {
    let mut result = hostname.trim().to_ascii_lowercase();
    while result.ends_with('.') {
        result.pop();
    }
    result
}

fn normalize_prompt_path(path: &str) -> String {
    let mut result = path.trim().to_string();
    while result.len() > 1 && result.ends_with('/') {
        result.pop();
    }
    result
}

// MARK: - SSH Clone Command Builder

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParsedSshInvocation {
    pub destination_index: usize,
    pub has_force_tty: bool,
    pub has_disable_tty: bool,
    pub has_explicit_remote_command_option: bool,
    pub trailing_arguments: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParsedSshWrapperInvocation {
    pub wrapper_flags: Vec<String>,
    pub has_separator: bool,
    pub ssh_arguments: Vec<String>,
}

pub fn parse_ssh_invocation(ssh_arguments: &[String]) -> Option<ParsedSshInvocation> {
    let mut index = 0usize;
    let mut has_force_tty = false;
    let mut has_disable_tty = false;
    let mut has_explicit_remote_command_option = false;

    while index < ssh_arguments.len() {
        let arg = &ssh_arguments[index];
        if arg == "--" {
            index += 1;
            break;
        }
        if !arg.starts_with('-') || arg == "-" {
            break;
        }
        let flags: Vec<char> = arg[1..].chars().collect();
        for (offset, &flag) in flags.iter().enumerate() {
            if matches!(flag, 'W' | 'G' | 'Q' | 'V' | 'O') {
                return None;
            }
            if flag == 't' {
                has_force_tty = true;
            }
            if matches!(flag, 'T' | 'N' | 'f') {
                has_disable_tty = true;
            }
            if !VALUE_OPTIONS.contains(flag) {
                continue;
            }
            let attached: String = flags[offset + 1..].iter().collect();
            let value = if attached.is_empty() {
                index += 1;
                if index >= ssh_arguments.len() {
                    return None;
                }
                ssh_arguments[index].clone()
            } else {
                attached
            };
            if flag == 'o'
                && let Some((key, val)) = split_ssh_option(&value)
            {
                let lower_val = val.to_ascii_lowercase();
                if key == "requesttty" {
                    if lower_val == "no" {
                        has_disable_tty = true;
                    } else if lower_val == "yes" || lower_val == "force" {
                        has_force_tty = true;
                    }
                } else if key == "remotecommand" && lower_val != "none" {
                    has_explicit_remote_command_option = true;
                }
            }
            break;
        }
        index += 1;
    }

    if index >= ssh_arguments.len() {
        return None;
    }
    Some(ParsedSshInvocation {
        destination_index: index,
        has_force_tty,
        has_disable_tty,
        has_explicit_remote_command_option,
        trailing_arguments: ssh_arguments[index + 1..].to_vec(),
    })
}

pub fn is_generated_remote_cd_command(command: &str) -> bool {
    command.starts_with(GENERATED_CD_PREFIX) && command.ends_with(GENERATED_CD_SUFFIX)
}

pub fn remote_cd_command(remote_directory: Option<&str>) -> Option<String> {
    let raw = remote_directory?.trim();
    if raw.is_empty() || contains_control_chars(raw) {
        return None;
    }
    let mut normalized = raw.to_string();
    while normalized.len() > 1 && normalized.ends_with('/') {
        normalized.pop();
    }
    if normalized == "~" {
        return None;
    }
    if let Some(suffix) = normalized.strip_prefix("~/") {
        if suffix.is_empty() {
            return None;
        }
        return Some(format!(
            "{GENERATED_CD_PREFIX}\"$HOME\"/{}{GENERATED_CD_SUFFIX}",
            shell_quote_posix(suffix)
        ));
    }
    if normalized.starts_with('/') {
        return Some(format!(
            "{GENERATED_CD_PREFIX}{}{GENERATED_CD_SUFFIX}",
            shell_quote_posix(&normalized)
        ));
    }
    None
}

pub fn apply_remote_directory(
    remote_directory: Option<&str>,
    ssh_arguments: &[String],
) -> Option<Vec<String>> {
    let parsed = parse_ssh_invocation(ssh_arguments)?;

    let had_generated_cd = if parsed.trailing_arguments.is_empty() {
        false
    } else if parsed.trailing_arguments.len() == 1
        && is_generated_remote_cd_command(&parsed.trailing_arguments[0])
    {
        true
    } else {
        return Some(ssh_arguments.to_vec());
    };

    if parsed.has_disable_tty || parsed.has_explicit_remote_command_option {
        return Some(ssh_arguments.to_vec());
    }

    let mut base = ssh_arguments[..=parsed.destination_index].to_vec();
    if let Some(cd_cmd) = remote_cd_command(remote_directory) {
        if !parsed.has_force_tty {
            base.insert(0, "-t".to_string());
        }
        base.push(cd_cmd);
        return Some(base);
    }

    if had_generated_cd && base.first().is_some_and(|a| a == "-t") {
        base.remove(0);
    }
    Some(base)
}

pub fn parse_wrapper_invocation(arguments: &[String]) -> Option<ParsedSshWrapperInvocation> {
    if arguments.len() <= 2 || arguments[1] != "+ssh" {
        return None;
    }
    let mut wrapper_flags = Vec::new();
    let mut has_separator = false;
    let mut index = 2usize;

    while index < arguments.len() {
        let arg = &arguments[index];
        if arg == "--help" {
            return None;
        }
        if arg == "--" {
            has_separator = true;
            index += 1;
            break;
        }
        if !arg.starts_with("--") {
            break;
        }
        wrapper_flags.push(arg.clone());
        index += 1;
    }
    if index >= arguments.len() {
        return None;
    }
    let ssh_arguments = arguments[index..].to_vec();
    let mut synth = Vec::with_capacity(ssh_arguments.len() + 1);
    synth.push("ssh".to_string());
    synth.extend(ssh_arguments.iter().cloned());
    SshConnectionIdentity::parse(&synth)?;

    Some(ParsedSshWrapperInvocation {
        wrapper_flags,
        has_separator,
        ssh_arguments,
    })
}

pub fn wrapper_flags(ssh_env: bool, ssh_terminfo: bool) -> Vec<String> {
    let mut flags = Vec::new();
    if !ssh_env {
        flags.push("--forward-env=false".to_string());
    }
    if !ssh_terminfo {
        flags.push("--terminfo=false".to_string());
    }
    flags
}

pub fn stripping_ghostty_forwarded_env_options(ssh_arguments: &[String]) -> Vec<String> {
    let mut result = Vec::with_capacity(ssh_arguments.len());
    let mut index = 0usize;

    while index < ssh_arguments.len() {
        let arg = &ssh_arguments[index];
        if arg == "--" || !arg.starts_with('-') || arg == "-" {
            result.extend_from_slice(&ssh_arguments[index..]);
            break;
        }
        if arg == "-o" && index + 1 < ssh_arguments.len() {
            if is_ghostty_injected_send_env_option(&ssh_arguments[index + 1]) {
                index += 2;
                continue;
            }
            result.push(arg.clone());
            result.push(ssh_arguments[index + 1].clone());
            index += 2;
            continue;
        }
        if let Some(rest) = arg.strip_prefix("-o")
            && !rest.is_empty()
        {
            if is_ghostty_injected_send_env_option(rest) {
                index += 1;
                continue;
            }
            result.push(arg.clone());
            index += 1;
            continue;
        }
        result.push(arg.clone());
        let flags: Vec<char> = arg[1..].chars().collect();
        for (offset, &flag) in flags.iter().enumerate() {
            if VALUE_OPTIONS.contains(flag) {
                if offset + 1 >= flags.len() && index + 1 < ssh_arguments.len() {
                    index += 1;
                    result.push(ssh_arguments[index].clone());
                }
                break;
            }
        }
        index += 1;
    }
    result
}

fn is_ghostty_injected_send_env_option(option_value: &str) -> bool {
    let Some((key, val)) = split_ssh_option(option_value) else {
        return false;
    };
    key == "sendenv" && GHOSTTY_INJECTED_SEND_ENV_VALUES.contains(&val)
}

pub fn environment_prefix_tokens(
    terminal_env: &HashMap<String, String>,
    inherited_env: &HashMap<String, String>,
) -> Vec<String> {
    let mut assignments = Vec::new();
    if let Some(term) = terminal_env.get("TERM")
        && !term.is_empty()
        && !contains_control_chars(term)
    {
        assignments.push(format!("TERM={term}"));
    }
    for &key in OPTIONAL_FORWARDED_ENV_KEYS {
        if let Some(val) = terminal_env.get(key)
            && !val.is_empty()
            && !contains_control_chars(val)
            && let Some(inherited) = inherited_env.get(key)
            && inherited != val
        {
            assignments.push(format!("{key}={val}"));
        }
    }
    if assignments.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::with_capacity(assignments.len() + 1);
    out.push("/usr/bin/env".to_string());
    out.extend(assignments);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(items: &[&str]) -> Vec<String> {
        items.iter().map(|x| (*x).to_string()).collect()
    }

    #[test]
    fn parses_options_uris_and_rejects_transport_invocations() {
        assert_eq!(
            SshConnectionIdentity::parse(&s(&["ssh", "build-box", "remote@other:command"]))
                .unwrap()
                .group_label(),
            "build-box"
        );
        assert_eq!(
            SshConnectionIdentity::parse(&s(&[
                "ssh",
                "-J",
                "jump.example",
                "-vvp2222",
                "-l",
                "alice",
                "-i",
                "/tmp/key with spaces",
                "target.example",
            ]))
            .unwrap()
            .group_label(),
            "alice@target.example:2222"
        );
        assert_eq!(
            SshConnectionIdentity::parse(&s(&["ssh", "-p", "22", "TARGET.EXAMPLE."]))
                .unwrap()
                .group_label(),
            "target.example"
        );
        assert_eq!(
            SshConnectionIdentity::parse(&s(&["ssh", "ssh://bob@[2001:db8::2]:2200"]))
                .unwrap()
                .group_label(),
            "bob@[2001:db8::2]:2200"
        );

        for bad in [
            s(&["ssh"]),
            s(&["ssh", "-G", "host"]),
            s(&["ssh", "-W", "target:22", "bastion"]),
            s(&["ssh", "ssh://user:password@host"]),
            s(&["ssh", "-N", "-L", "8080:127.0.0.1:80", "bastion"]),
            s(&["ssh", "git@github.com", "git-upload-pack 'org/repo.git'"]),
            s(&["ssh", "user@host", "rsync", "--server", ".", "/dst"]),
            s(&["ssh", "user@host", "scp", "-t", "/tmp/file"]),
        ] {
            assert_eq!(SshConnectionIdentity::parse(&bad), None, "expected None for {bad:?}");
        }
    }

    #[test]
    fn parses_wrapper_and_prompt_directories() {
        let wrapped = SshConnectionIdentity::parse_wrapper(&s(&[
            "adeck",
            "+ssh",
            "--forward-env",
            "--",
            "-p",
            "2222",
            "alice@devbox",
        ]))
        .unwrap();
        assert_eq!(wrapped.group_label(), "alice@devbox:2222");

        let locals = s(&["Local-Mac", "localhost"]);
        assert_eq!(
            parse_remote_prompt_directory(
                "(base) alice@vm-devbox-01:~/aiworkspace/ (main)$ ls",
                "198.51.100.42",
                &locals
            )
            .as_deref(),
            Some("~/aiworkspace")
        );
        assert_eq!(
            parse_remote_prompt_directory(
                "[alice@devbox aiworkspace]$ ls",
                "198.51.100.42",
                &locals
            )
            .as_deref(),
            Some("aiworkspace")
        );
        assert_eq!(
            parse_remote_prompt_directory(
                "alice@devbox:~/aiworkspace\n❯ ls",
                "198.51.100.42",
                &locals
            )
            .as_deref(),
            Some("~/aiworkspace")
        );
        assert_eq!(
            parse_remote_prompt_directory(
                "dev@Local-Mac:~/Projects/local$ ssh alice@198.51.100.42",
                "198.51.100.42",
                &locals
            ),
            None
        );
    }

    #[test]
    fn builds_clone_commands_and_strips_ghostty_sendenv() {
        let applied = apply_remote_directory(Some("~/my project"), &s(&["alice@devbox"])).unwrap();
        assert_eq!(applied[0], "-t");
        assert_eq!(applied[1], "alice@devbox");
        assert!(is_generated_remote_cd_command(&applied[2]));

        let stripped = stripping_ghostty_forwarded_env_options(&s(&[
            "-o",
            "SendEnv=COLORTERM",
            "-oSendEnv=TERM_PROGRAM",
            "-o",
            "ServerAliveInterval=30",
            "alice@devbox",
        ]));
        assert_eq!(stripped, s(&["-o", "ServerAliveInterval=30", "alice@devbox"]));
    }
}
