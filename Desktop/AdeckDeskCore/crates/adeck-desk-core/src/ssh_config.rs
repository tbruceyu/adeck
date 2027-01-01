//! Read-only OpenSSH client configuration (`~/.ssh/config` + `Include`) parser.
//!
//! Never opens network sockets or invokes `ssh`, so SSH-agent / biometric
//! hardware prompts are never triggered while discovering configured hosts.

use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

const MAX_INCLUDE_DEPTH: usize = 8;

/// One concrete host entry discovered from `~/.ssh/config`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct SshConfigHostEntry {
    pub alias: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub user: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub port: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub identity_file: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub proxy_jump: Option<String>,
}

impl SshConfigHostEntry {
    /// Display target address (`user@host[:port]` or `alias`).
    pub fn display_address(&self) -> String {
        let target_host = match self.host_name.as_deref() {
            Some(h) if !h.is_empty() => h,
            _ => self.alias.as_str(),
        };
        let prefixed = match self.user.as_deref() {
            Some(u) if !u.is_empty() => format!("{u}@{target_host}"),
            _ => target_host.to_string(),
        };
        match self.port {
            Some(p) if p != 22 => format!("{prefixed}:{p}"),
            _ => prefixed,
        }
    }
}

#[derive(Debug, Clone)]
struct MutableHostEntry {
    alias: String,
    host_name: Option<String>,
    user: Option<String>,
    port: Option<u16>,
    identity_file: Option<String>,
    proxy_jump: Option<String>,
}

impl MutableHostEntry {
    fn new(alias: String) -> Self {
        Self {
            alias,
            host_name: None,
            user: None,
            port: None,
            identity_file: None,
            proxy_jump: None,
        }
    }

    fn build(self) -> SshConfigHostEntry {
        SshConfigHostEntry {
            alias: self.alias,
            host_name: self.host_name,
            user: self.user,
            port: self.port,
            identity_file: self.identity_file,
            proxy_jump: self.proxy_jump,
        }
    }
}

/// Loads `~/.ssh/config` from `home_dir` (or `$HOME` / `%USERPROFILE%` when `None`).
pub fn load_default(home_dir: Option<&Path>) -> Vec<SshConfigHostEntry> {
    let resolved_home = home_dir.map(PathBuf::from).or_else(default_home_dir);
    let Some(home) = resolved_home else {
        return Vec::new();
    };
    let ssh_dir = home.join(".ssh");
    let config_path = ssh_dir.join("config");
    parse_file(&config_path, Some(&ssh_dir))
}

/// Parses an OpenSSH config file, recursively expanding `Include` directives
/// up to depth 8 with cycle protection.
pub fn parse_file(path: &Path, ssh_directory: Option<&Path>) -> Vec<SshConfigHostEntry> {
    let base_dir = ssh_directory
        .map(PathBuf::from)
        .or_else(|| path.parent().map(PathBuf::from))
        .unwrap_or_else(|| PathBuf::from("."));
    let mut visited = HashSet::new();
    let mut builders: HashMap<String, MutableHostEntry> = HashMap::new();
    let mut order: Vec<String> = Vec::new();

    parse_file_recursive(path, &base_dir, 0, &mut visited, &mut builders, &mut order);

    order
        .into_iter()
        .filter_map(|alias| builders.remove(&alias).map(MutableHostEntry::build))
        .collect()
}

/// Pure text parser without touching disk (ignores `Include` directives).
pub fn parse_contents(contents: &str) -> Vec<SshConfigHostEntry> {
    let mut builders: HashMap<String, MutableHostEntry> = HashMap::new();
    let mut order: Vec<String> = Vec::new();
    parse_lines(contents, None, 0, None, &mut builders, &mut order);
    order
        .into_iter()
        .filter_map(|alias| builders.remove(&alias).map(MutableHostEntry::build))
        .collect()
}

fn parse_file_recursive(
    path: &Path,
    ssh_directory: &Path,
    depth: usize,
    visited: &mut HashSet<PathBuf>,
    builders: &mut HashMap<String, MutableHostEntry>,
    order: &mut Vec<String>,
) {
    if depth > MAX_INCLUDE_DEPTH {
        return;
    }
    let canonical = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    if !visited.insert(canonical) {
        return;
    }
    let Ok(contents) = fs::read_to_string(path) else {
        return;
    };
    parse_lines(
        &contents,
        Some(ssh_directory),
        depth,
        Some(visited),
        builders,
        order,
    );
}

fn parse_lines(
    contents: &str,
    ssh_directory: Option<&Path>,
    depth: usize,
    mut visited: Option<&mut HashSet<PathBuf>>,
    builders: &mut HashMap<String, MutableHostEntry>,
    order: &mut Vec<String>,
) {
    let mut active_aliases: Vec<String> = Vec::new();
    let mut in_match_block = false;

    for raw_line in contents.lines() {
        let trimmed = strip_comment(raw_line).trim();
        if trimmed.is_empty() {
            continue;
        }
        let Some((key, value)) = split_directive(trimmed) else {
            continue;
        };
        let lower_key = key.to_ascii_lowercase();

        match lower_key.as_str() {
            "include" => {
                let (Some(ssh_dir), Some(vis)) = (ssh_directory, visited.as_deref_mut()) else {
                    continue;
                };
                for pattern in tokenize_arguments(value) {
                    for matched_path in resolve_include_pattern(&pattern, ssh_dir) {
                        parse_file_recursive(
                            &matched_path,
                            ssh_dir,
                            depth + 1,
                            vis,
                            builders,
                            order,
                        );
                    }
                }
            }
            "match" => {
                in_match_block = true;
                active_aliases.clear();
            }
            "host" => {
                in_match_block = false;
                let mut concrete = Vec::new();
                for pattern in tokenize_arguments(value) {
                    if !is_concrete_alias(&pattern) {
                        continue;
                    }
                    if !builders.contains_key(&pattern) {
                        builders.insert(pattern.clone(), MutableHostEntry::new(pattern.clone()));
                        order.push(pattern.clone());
                    }
                    concrete.push(pattern);
                }
                active_aliases = concrete;
            }
            _ => {
                if in_match_block || active_aliases.is_empty() {
                    continue;
                }
                // OpenSSH uses first-match-wins per option; only fill None fields.
                for alias in &active_aliases {
                    let Some(entry) = builders.get_mut(alias) else {
                        continue;
                    };
                    match lower_key.as_str() {
                        "hostname" => {
                            if entry.host_name.is_none() {
                                entry.host_name = Some(unquote(value));
                            }
                        }
                        "user" => {
                            if entry.user.is_none() {
                                entry.user = Some(unquote(value));
                            }
                        }
                        "port" => {
                            if entry.port.is_none()
                                && let Ok(p) = unquote(value).parse::<u16>()
                                && p >= 1
                            {
                                entry.port = Some(p);
                            }
                        }
                        "identityfile" => {
                            if entry.identity_file.is_none() {
                                entry.identity_file = Some(unquote(value));
                            }
                        }
                        "proxyjump" => {
                            let v = unquote(value);
                            if entry.proxy_jump.is_none() && !v.eq_ignore_ascii_case("none") {
                                entry.proxy_jump = Some(v);
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
    }
}

fn is_concrete_alias(pattern: &str) -> bool {
    !pattern.is_empty()
        && !pattern.starts_with('!')
        && !pattern.contains('*')
        && !pattern.contains('?')
}

fn strip_comment(line: &str) -> &str {
    let mut in_quotes = false;
    for (idx, ch) in line.char_indices() {
        if ch == '"' {
            in_quotes = !in_quotes;
        } else if ch == '#' && !in_quotes {
            return &line[..idx];
        }
    }
    line
}

fn split_directive(line: &str) -> Option<(&str, &str)> {
    let split_idx = line
        .char_indices()
        .find(|(_, ch)| ch.is_whitespace() || *ch == '=')
        .map(|(i, _)| i)?;
    if split_idx == 0 {
        return None;
    }
    let key = &line[..split_idx];
    let mut rest = line[split_idx..].trim_start();
    if let Some(after_eq) = rest.strip_prefix('=') {
        rest = after_eq.trim_start();
    }
    let rest = rest.trim();
    if rest.is_empty() {
        return None;
    }
    Some((key, rest))
}

fn tokenize_arguments(raw: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut in_quotes = false;
    for ch in raw.chars() {
        if ch == '"' {
            in_quotes = !in_quotes;
        } else if ch.is_whitespace() && !in_quotes {
            if !current.is_empty() {
                tokens.push(std::mem::take(&mut current));
            }
        } else {
            current.push(ch);
        }
    }
    if !current.is_empty() {
        tokens.push(current);
    }
    tokens
}

fn unquote(value: &str) -> String {
    let trimmed = value.trim();
    if trimmed.len() >= 2 && trimmed.starts_with('"') && trimmed.ends_with('"') {
        trimmed[1..trimmed.len() - 1].to_string()
    } else {
        trimmed.to_string()
    }
}

fn default_home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .map(PathBuf::from)
}

fn expand_tilde(pattern: &str) -> PathBuf {
    if pattern == "~" {
        return default_home_dir().unwrap_or_else(|| PathBuf::from(pattern));
    }
    if let Some(rest) = pattern.strip_prefix("~/")
        && let Some(home) = default_home_dir()
    {
        return home.join(rest);
    }
    PathBuf::from(pattern)
}

fn resolve_include_pattern(pattern: &str, ssh_directory: &Path) -> Vec<PathBuf> {
    let expanded = if pattern == "~" || pattern.starts_with("~/") {
        expand_tilde(pattern)
    } else {
        let p = Path::new(pattern);
        if p.is_absolute() {
            p.to_path_buf()
        } else {
            ssh_directory.join(p)
        }
    };

    let expanded_str = expanded.to_string_lossy();
    if !expanded_str.contains('*') && !expanded_str.contains('?') {
        return if expanded.is_file() {
            vec![expanded]
        } else {
            Vec::new()
        };
    }

    let Some(parent) = expanded.parent() else {
        return Vec::new();
    };
    let Some(file_pattern) = expanded.file_name().and_then(|s| s.to_str()) else {
        return Vec::new();
    };
    let Ok(read_dir) = fs::read_dir(parent) else {
        return Vec::new();
    };

    let mut matched: Vec<PathBuf> = read_dir
        .filter_map(|res| res.ok())
        .filter_map(|entry| {
            let name = entry.file_name();
            let name_str = name.to_str()?;
            if name_str.starts_with('.') {
                return None;
            }
            let path = entry.path();
            if !path.is_file() {
                return None;
            }
            if wildcard_match(file_pattern, name_str) {
                Some(path)
            } else {
                None
            }
        })
        .collect();
    matched.sort_by(|a, b| a.file_name().cmp(&b.file_name()));
    matched
}

/// Cross-platform glob matcher supporting `*` and `?` (avoids POSIX-only `fnmatch`).
fn wildcard_match(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.chars().collect();
    let t: Vec<char> = text.chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let (mut star_p, mut star_t) = (None::<usize>, 0usize);

    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star_p = Some(pi);
            star_t = ti;
            pi += 1;
        } else if let Some(sp) = star_p {
            pi = sp + 1;
            star_t += 1;
            ti = star_t;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn skips_wildcards_and_respects_first_match_wins() {
        let config = r#"
        # Global defaults
        Host *
            ServerAliveInterval 30

        Host devbox prod-gpu !badhost *.internal
            User alice
            Port 2222
            IdentityFile ~/.ssh/id_ed25519
            ProxyJump bastion

        Host devbox
            HostName 10.0.0.42
            User ignored-second-user
        "#;

        let entries = parse_contents(config);
        let aliases: Vec<&str> = entries.iter().map(|e| e.alias.as_str()).collect();
        assert_eq!(aliases, vec!["devbox", "prod-gpu"]);
        assert_eq!(entries[0].user.as_deref(), Some("alice"));
        assert_eq!(entries[0].host_name.as_deref(), Some("10.0.0.42"));
        assert_eq!(entries[0].port, Some(2222));
        assert_eq!(entries[0].proxy_jump.as_deref(), Some("bastion"));
        assert_eq!(entries[0].display_address(), "alice@10.0.0.42:2222");
        assert_eq!(entries[1].user.as_deref(), Some("alice"));
        assert_eq!(entries[1].host_name, None);
    }

    #[test]
    fn supports_include_globs_and_cycle_guard() {
        let root = std::env::temp_dir().join(format!("adeck-ssh-cfg-{}", std::process::id()));
        let sub = root.join("config.d");
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&sub).unwrap();

        fs::write(
            root.join("config"),
            "Include config.d/*.conf\nHost local-alias\n    HostName 192.168.1.5\n",
        )
        .unwrap();
        fs::write(
            sub.join("work.conf"),
            "Include config.d/*.conf\nHost gpu-01\n    HostName 198.51.100.40\n    User ml\n",
        )
        .unwrap();

        let entries = parse_file(&root.join("config"), Some(&root));
        let aliases: Vec<&str> = entries.iter().map(|e| e.alias.as_str()).collect();
        assert_eq!(aliases, vec!["gpu-01", "local-alias"]);
        assert_eq!(entries[0].display_address(), "ml@198.51.100.40");

        let _ = fs::remove_dir_all(&root);
    }
}
