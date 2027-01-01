//! Canonical cross-platform terminal title and subtitle presentation resolver
//! shared by macOS hosts, AdeckDaemon, and mobile/web remote clients.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalPresentation {
    pub title: String,
    pub subtitle: String,
    pub has_live_agent: bool,
}

/// Resolves a clean, disambiguated terminal title for remote lists without
/// leaking Ghostty's `"👻"` placeholder, truncated raw `/Users/...` paths,
/// or bare `user@host` shell defaults.
pub fn resolve_terminal_title(
    title_override: Option<&str>,
    agent_title: Option<&str>,
    surface_title: &str,
    working_directory: Option<&str>,
    remote_host: Option<&str>,
    fallback_title: &str,
) -> String {
    if let Some(override_title) = non_empty_trimmed(title_override) {
        return override_title.to_string();
    }
    if let Some(agent) = non_empty_trimmed(agent_title)
        && !is_placeholder_or_raw_path(agent)
    {
        return agent.to_string();
    }

    let folder_name = non_empty_trimmed(working_directory).and_then(folder_basename);
    let trimmed_host = non_empty_trimmed(remote_host);
    let cleaned_surface = strip_leading_noise(surface_title);

    if !cleaned_surface.is_empty() && !is_placeholder(&cleaned_surface) {
        if let Some((_, path_part)) = parse_user_host_title(&cleaned_surface) {
            if let Some(path) = path_part
                && let Some(leaf) = folder_basename(path)
            {
                return leaf;
            }
            if let Some(folder) = folder_name {
                return folder;
            }
        } else if looks_like_filesystem_path(&cleaned_surface) {
            if let Some(leaf) = folder_basename(&cleaned_surface) {
                return leaf;
            }
        } else {
            return cleaned_surface;
        }
    }

    if let Some(folder) = folder_name {
        return folder;
    }
    if let Some(host) = trimmed_host {
        return host.to_string();
    }
    fallback_title.to_string()
}

/// Resolves a clean, disambiguated title and subtitle for mobile/web terminal
/// lists and navigation bars, preferring live Agent session titles and stripping
/// Ghostty placeholders, raw paths, and bare `user@host` prompt defaults even
/// when connected to an older host.
#[allow(clippy::too_many_arguments)]
pub fn resolve_terminal_presentation(
    name: &str,
    cwd: Option<&str>,
    agent_name: Option<&str>,
    remote_host: Option<&str>,
    matching_agent_title: Option<&str>,
    matching_agent_cwd: Option<&str>,
    matching_agent_display_name: Option<&str>,
    has_matching_agent: bool,
    device_name: &str,
    fallback_title: &str,
) -> TerminalPresentation {
    let effective_cwd = non_empty_trimmed(matching_agent_cwd).or_else(|| non_empty_trimmed(cwd));
    let folder_name = effective_cwd.and_then(folder_basename);
    let compact_path = effective_cwd.map(abbreviate_home_path);
    let trimmed_host = non_empty_trimmed(remote_host).map(str::to_string);
    let effective_agent_name = non_empty_trimmed(matching_agent_display_name)
        .or_else(|| non_empty_trimmed(agent_name))
        .map(str::to_string);

    // 1. Live Agent session bound to this terminal always provides the clearest title.
    if has_matching_agent
        && let Some(agent_title) = non_empty_trimmed(matching_agent_title)
        && !is_placeholder_or_raw_path(agent_title)
    {
        let mut parts: Vec<String> = Vec::new();
        if let Some(ref name) = effective_agent_name {
            parts.push(name.clone());
        }
        if let Some(ref host) = trimmed_host {
            parts.push(host.clone());
        }
        if let Some(ref folder) = folder_name {
            parts.push(folder.clone());
        }
        let subtitle = if parts.is_empty() {
            device_name.to_string()
        } else {
            parts.join(" · ")
        };
        return TerminalPresentation {
            title: agent_title.to_string(),
            subtitle,
            has_live_agent: true,
        };
    }

    // 2. Clean raw terminal name from host (handling older hosts that send raw OSC titles).
    let cleaned = strip_leading_noise(name);
    let mut derived_subtitle_path: Option<String> = None;
    let mut derived_host: Option<String> = None;

    let resolved_title: Option<String> = if cleaned.is_empty() || is_placeholder(&cleaned) {
        None
    } else if let Some((user_host, path_part)) = parse_user_host_title(&cleaned) {
        derived_host = Some(user_host.to_string());
        if let Some(path) = path_part {
            derived_subtitle_path = Some(abbreviate_home_path(path));
            folder_basename(path)
        } else {
            folder_name.clone()
        }
    } else if looks_like_filesystem_path(&cleaned) {
        derived_subtitle_path = Some(abbreviate_home_path(&cleaned));
        folder_basename(&cleaned)
    } else {
        Some(cleaned)
    };

    let final_title = resolved_title
        .or_else(|| folder_name.clone())
        .or_else(|| trimmed_host.clone())
        .or_else(|| derived_host.clone())
        .unwrap_or_else(|| fallback_title.to_string());

    let mut subtitle_parts: Vec<String> = Vec::new();
    if let Some(ref agent) = effective_agent_name {
        subtitle_parts.push(agent.clone());
    }
    if let Some(host) = trimmed_host.or(derived_host)
        && host != final_title
    {
        subtitle_parts.push(host);
    }
    if let Some(path) = compact_path.or(derived_subtitle_path) {
        if path != final_title {
            subtitle_parts.push(path);
        }
    } else if let Some(ref folder) = folder_name
        && folder != &final_title
    {
        subtitle_parts.push(folder.clone());
    }

    let subtitle = if subtitle_parts.is_empty() {
        device_name.to_string()
    } else {
        subtitle_parts.join(" · ")
    };

    TerminalPresentation {
        title: final_title,
        subtitle,
        has_live_agent: has_matching_agent || effective_agent_name.is_some(),
    }
}

fn non_empty_trimmed(raw: Option<&str>) -> Option<&str> {
    let trimmed = raw?.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed)
    }
}

fn strip_leading_noise(raw: &str) -> String {
    let mut value = raw.trim();
    while let Some(rest) = value.strip_prefix('🔔') {
        value = rest.trim();
    }
    value.to_string()
}

fn is_placeholder(value: &str) -> bool {
    value == "👻" || value.eq_ignore_ascii_case("ghostty")
}

fn is_placeholder_or_raw_path(value: &str) -> bool {
    let cleaned = strip_leading_noise(value);
    cleaned.is_empty() || is_placeholder(&cleaned) || looks_like_filesystem_path(&cleaned)
}

fn looks_like_filesystem_path(value: &str) -> bool {
    if value.starts_with('/') || value.starts_with("~/") || value == "~" {
        return true;
    }
    if (value.starts_with(".../") || value.starts_with("…/")) && !value.contains(' ') {
        return true;
    }
    false
}

fn parse_user_host_title(value: &str) -> Option<(&str, Option<&str>)> {
    let at_idx = value.find('@')?;
    let user = &value[..at_idx];
    if user.is_empty() || user.chars().any(char::is_whitespace) || user.contains('/') {
        return None;
    }
    let after_at = &value[at_idx + 1..];
    if let Some(colon_rel) = after_at.find(':') {
        let host = &after_at[..colon_rel];
        if host.is_empty() || host.chars().any(char::is_whitespace) || host.contains('/') {
            return None;
        }
        let user_host = &value[..at_idx + 1 + colon_rel];
        let remainder = after_at[colon_rel + 1..].trim();
        let path = if remainder.is_empty() {
            None
        } else {
            Some(remainder)
        };
        return Some((user_host, path));
    }
    if after_at.is_empty() || after_at.chars().any(char::is_whitespace) || after_at.contains('/') {
        return None;
    }
    Some((value, None))
}

fn folder_basename(path: &str) -> Option<String> {
    let mut trimmed = path.trim();
    while trimmed.len() > 1 && trimmed.ends_with('/') {
        trimmed = &trimmed[..trimmed.len() - 1];
    }
    if trimmed.is_empty() {
        return None;
    }
    if trimmed == "/" || trimmed == "~" {
        return Some(trimmed.to_string());
    }
    let leaf = trimmed.rsplit('/').next().unwrap_or(trimmed);
    if leaf.is_empty() {
        None
    } else {
        Some(leaf.to_string())
    }
}

fn abbreviate_home_path(path: &str) -> String {
    let trimmed = path.trim();
    for prefix in ["/Users/", "/home/"] {
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            if let Some(slash) = rest.find('/') {
                return format!("~{}", &rest[slash..]);
            }
            return "~".to_string();
        }
    }
    trimmed.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolve_terminal_title_strips_placeholders_and_raw_paths() {
        assert_eq!(
            resolve_terminal_title(None, None, "👻", Some("/Users/dev/Projects/adeck"), None, "Terminal"),
            "adeck"
        );
        assert_eq!(
            resolve_terminal_title(None, None, "Ghostty", None, Some("prod-box"), "Terminal"),
            "prod-box"
        );
        assert_eq!(
            resolve_terminal_title(None, None, "alice@prod:/srv/app", None, None, "Terminal"),
            "app"
        );
        assert_eq!(
            resolve_terminal_title(None, None, "alice@prod", Some("/Users/dev/work"), None, "Terminal"),
            "work"
        );
        assert_eq!(
            resolve_terminal_title(None, None, "🔔 …/adeck1", None, None, "Terminal"),
            "adeck1"
        );
        assert_eq!(
            resolve_terminal_title(Some("Custom Tab"), Some("Agent Task"), "👻", None, None, "Terminal"),
            "Custom Tab"
        );
        assert_eq!(
            resolve_terminal_title(None, Some("Fix reconnect loop"), "👻", Some("/Users/dev/adeck1"), None, "Terminal"),
            "Fix reconnect loop"
        );
    }

    #[test]
    fn resolve_terminal_presentation_prefers_live_agent_and_abbreviates_paths() {
        let pres = resolve_terminal_presentation(
            "👻",
            Some("/Users/dev/Projects/adeck1"),
            None,
            None,
            Some("Refactor remote access"),
            Some("/Users/dev/Projects/adeck1"),
            Some("Claude Code"),
            true,
            "My Mac",
            "Terminal",
        );
        assert_eq!(pres.title, "Refactor remote access");
        assert_eq!(pres.subtitle, "Claude Code · adeck1");
        assert!(pres.has_live_agent);

        let fallback = resolve_terminal_presentation(
            "alice@devbox:~/repo",
            None,
            None,
            None,
            None,
            None,
            None,
            false,
            "My Mac",
            "Terminal",
        );
        assert_eq!(fallback.title, "repo");
        assert_eq!(fallback.subtitle, "alice@devbox · ~/repo");
        assert!(!fallback.has_live_agent);

        let bare_placeholder = resolve_terminal_presentation(
            "👻",
            None,
            None,
            None,
            None,
            None,
            None,
            false,
            "My Mac",
            "Terminal",
        );
        assert_eq!(bare_placeholder.title, "Terminal");
        assert_eq!(bare_placeholder.subtitle, "My Mac");
        assert!(!bare_placeholder.has_live_agent);
    }
}
