use crate::driver::{ArgvOptions, LaunchSurface};
use crate::manifest::{AgentDescriptor, CliContract, PromptMode, ResumeStyle};
use crate::transcript_signals::{
    normalize_effort, normalize_permission_mode, split_agy_model_and_effort,
};

fn canonical_agent_key(agent_id: &str) -> String {
    match agent_id.trim().to_ascii_lowercase().as_str() {
        "claude" | "claude_code" | "claude-code" => "claude".to_string(),
        "codex" => "codex".to_string(),
        "traecli" | "traex" | "trae" | "trae-cli" | "trae-agent" | "traecn" => {
            "traecli".to_string()
        }
        "cursor" | "cursor_cli" | "cursor-cli" | "cursor-agent" | "agent" => "cursor".to_string(),
        "antigravity" | "agy" | "antigravity-cli" | "google-antigravity" | "googleantigravity" => {
            "antigravity".to_string()
        }
        "gemini" | "gemini-cli" => "gemini".to_string(),
        "opencode" | "open-code" => "opencode".to_string(),
        other => other.to_string(),
    }
}

fn cursor_model_with_effort(model: &str, effort: &str) -> String {
    if let Some(open) = model.rfind('[')
        && model.ends_with(']')
    {
        let prefix = &model[..open];
        let inner = &model[open + 1..model.len() - 1];
        let mut options: Vec<String> = inner
            .split(',')
            .map(str::trim)
            .filter(|part| !part.is_empty() && !part.starts_with("effort="))
            .map(ToString::to_string)
            .collect();
        options.push(format!("effort={effort}"));
        return format!("{prefix}[{}]", options.join(","));
    }
    format!("{model}[effort={effort}]")
}

/// Computes `(pre_resume_flags, post_resume_flags)` for a non-interactive CLI
/// invocation from a canonical permission mode (`defaultMode`, `acceptEdits`,
/// `plan`, `readOnly`, `fullAccess`) and/or legacy `bypass_permissions`.
///
/// `pre_resume_flags` are emitted right after the first subcommand token (e.g.
/// `codex exec --sandbox workspace-write resume <id>`) because Codex and
/// TraeCLI reject `--sandbox` after `resume`.
pub fn permission_mode_flags(
    agent_id: &str,
    permission_mode: Option<&str>,
    bypass_permissions: bool,
    cli: &CliContract,
) -> (Vec<String>, Vec<String>) {
    let normalized = normalize_permission_mode(permission_mode);
    let effective = match normalized.as_deref() {
        Some(mode) => Some(mode),
        None if bypass_permissions => Some("fullAccess"),
        None => None,
    };
    let Some(mode) = effective else {
        return (Vec::new(), Vec::new());
    };
    if mode == "defaultMode" {
        return (Vec::new(), Vec::new());
    }

    match canonical_agent_key(agent_id).as_str() {
        "claude" => match mode {
            "fullAccess" => (Vec::new(), vec!["--dangerously-skip-permissions".to_string()]),
            "acceptEdits" => (
                Vec::new(),
                vec!["--permission-mode".to_string(), "acceptEdits".to_string()],
            ),
            "plan" | "readOnly" => (
                Vec::new(),
                vec!["--permission-mode".to_string(), "plan".to_string()],
            ),
            _ => (Vec::new(), Vec::new()),
        },
        "codex" => match mode {
            "fullAccess" => (
                Vec::new(),
                vec!["--dangerously-bypass-approvals-and-sandbox".to_string()],
            ),
            "acceptEdits" => (
                vec!["--sandbox".to_string(), "workspace-write".to_string()],
                Vec::new(),
            ),
            "plan" | "readOnly" => (
                vec!["--sandbox".to_string(), "read-only".to_string()],
                Vec::new(),
            ),
            _ => (Vec::new(), Vec::new()),
        },
        "traecli" => match mode {
            "fullAccess" => (
                Vec::new(),
                vec!["--dangerously-bypass-approvals-and-sandbox".to_string()],
            ),
            "acceptEdits" => (
                vec!["--sandbox".to_string(), "workspace-write".to_string()],
                vec!["--permission-mode".to_string(), "auto".to_string()],
            ),
            "plan" | "readOnly" => (
                vec!["--sandbox".to_string(), "read-only".to_string()],
                Vec::new(),
            ),
            _ => (Vec::new(), Vec::new()),
        },
        "cursor" => match mode {
            "fullAccess" => (Vec::new(), vec!["--force".to_string()]),
            "acceptEdits" => (
                Vec::new(),
                vec![
                    "--force".to_string(),
                    "--sandbox".to_string(),
                    "enabled".to_string(),
                ],
            ),
            "plan" | "readOnly" => (
                Vec::new(),
                vec!["--mode".to_string(), "plan".to_string()],
            ),
            _ => (Vec::new(), Vec::new()),
        },
        "antigravity" => match mode {
            "fullAccess" => (Vec::new(), vec!["--dangerously-skip-permissions".to_string()]),
            "acceptEdits" => (
                Vec::new(),
                vec!["--mode".to_string(), "accept-edits".to_string()],
            ),
            "plan" | "readOnly" => (
                Vec::new(),
                vec!["--mode".to_string(), "plan".to_string()],
            ),
            _ => (Vec::new(), Vec::new()),
        },
        "gemini" => match mode {
            "fullAccess" => (Vec::new(), vec!["--yolo".to_string()]),
            "acceptEdits" => (
                Vec::new(),
                vec!["--approval-mode".to_string(), "auto_edit".to_string()],
            ),
            "plan" | "readOnly" => (
                Vec::new(),
                vec!["--approval-mode".to_string(), "plan".to_string()],
            ),
            _ => (Vec::new(), Vec::new()),
        },
        "opencode" => match mode {
            "fullAccess" | "acceptEdits" => (
                Vec::new(),
                vec!["--agent".to_string(), "build".to_string()],
            ),
            "plan" | "readOnly" => (
                Vec::new(),
                vec!["--agent".to_string(), "plan".to_string()],
            ),
            _ => (Vec::new(), Vec::new()),
        },
        _ => {
            if mode == "fullAccess" {
                (Vec::new(), cli.permission_bypass_args.clone())
            } else {
                (Vec::new(), Vec::new())
            }
        }
    }
}

/// Resolves `(effective_model, effort_flags)` for a non-interactive CLI run.
///
/// - For Antigravity (`agy`), strips any legacy effort suffix from known base
///   models when an explicit `reasoning_effort` is set, because `agy` ignores
///   `--effort` if the model ID already carries an effort suffix.
/// - For Cursor, encodes `[effort=<level>]` directly into `--model` when a
///   model is provided.
/// - For Codex / TraeCLI, emits `-c model_reasoning_effort="<level>"`.
/// - For Claude, emits `--effort <level>`.
pub fn resolve_model_and_effort_flags(
    agent_id: &str,
    model: Option<&str>,
    reasoning_effort: Option<&str>,
) -> (Option<String>, Vec<String>) {
    let cleaned_model = model
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("default"))
        .map(ToString::to_string);
    let normalized_effort = normalize_effort(reasoning_effort);

    let Some(effort) = normalized_effort else {
        return (cleaned_model, Vec::new());
    };

    match canonical_agent_key(agent_id).as_str() {
        "claude" => (cleaned_model, vec!["--effort".to_string(), effort]),
        "antigravity" => {
            let resolved_model = cleaned_model.map(|raw| {
                let (base, _) = split_agy_model_and_effort(&raw);
                if base.is_empty() { raw } else { base }
            });
            // Clamp unsupported per-model effort levels for known `agy` models so
            // `agy` never aborts with an invalid model/effort error.
            let effective_effort = match resolved_model.as_deref() {
                Some("gemini-pro-orchestrator-neon" | "gemini-pro-orchestrator") => {
                    return (resolved_model, Vec::new());
                }
                Some("gemini-4-carbon" | "claude-opus-5-5" | "claude-sonnet-5-5")
                    if matches!(effort.as_str(), "xhigh" | "max") =>
                {
                    "high".to_string()
                }
                Some("gemini-4-neon" | "gemini-helium" | "gemini-4-hydrogen")
                    if effort == "max" =>
                {
                    "xhigh".to_string()
                }
                _ => effort,
            };
            (resolved_model, vec!["--effort".to_string(), effective_effort])
        }
        "codex" | "traecli" => {
            let clamped = if effort == "max" {
                "xhigh".to_string()
            } else {
                effort
            };
            (
                cleaned_model,
                vec![
                    "-c".to_string(),
                    format!("model_reasoning_effort=\"{clamped}\""),
                ],
            )
        }
        "cursor" => {
            let clamped = if effort == "max" {
                "xhigh".to_string()
            } else {
                effort
            };
            let resolved_model = cleaned_model.map(|m| cursor_model_with_effort(&m, &clamped));
            (resolved_model, Vec::new())
        }
        _ => (cleaned_model, Vec::new()),
    }
}

/// Appends non-interactive CLI flags, resume syntax, model flag, and prompt-quoting guards
/// strictly according to the agent's declared `CliContract`.
pub fn append_non_interactive_args(
    args: &mut Vec<String>,
    base_args: &[String],
    extra_flags: &[String],
    cli: &CliContract,
    effective_model: Option<&str>,
    resume_id: Option<&str>,
    prompt_text: &str,
) {
    append_non_interactive_args_with_pre_resume(
        args,
        base_args,
        &[],
        extra_flags,
        cli,
        effective_model,
        resume_id,
        prompt_text,
    );
}

#[allow(clippy::too_many_arguments)]
pub fn append_non_interactive_args_with_pre_resume(
    args: &mut Vec<String>,
    base_args: &[String],
    pre_resume_flags: &[String],
    extra_flags: &[String],
    cli: &CliContract,
    effective_model: Option<&str>,
    resume_id: Option<&str>,
    prompt_text: &str,
) {
    let subcommand_resume = cli.resume_style == ResumeStyle::SubcommandAfterFirst
        && resume_id.is_some()
        && cli.resume_flag.is_some();

    if subcommand_resume {
        if let Some(first) = base_args.first() {
            args.push(first.clone());
        }
        args.extend(pre_resume_flags.iter().cloned());
        if let (Some(rid), Some(flag)) = (resume_id, cli.resume_flag.as_deref()) {
            args.push(flag.to_string());
            args.push(rid.to_string());
        }
        args.extend(base_args.iter().skip(1).cloned());
    } else {
        args.extend(base_args.iter().cloned());
        args.extend(pre_resume_flags.iter().cloned());
    }

    args.extend(extra_flags.iter().cloned());

    if !subcommand_resume
        && let (Some(rid), Some(flag)) = (resume_id, cli.resume_flag.as_deref())
    {
        args.push(flag.to_string());
        args.push(rid.to_string());
    }

    if let (Some(model), Some(flag)) = (effective_model, cli.model_flag.as_deref()) {
        args.push(flag.to_string());
        args.push(model.to_string());
    }

    match cli.prompt_mode {
        PromptMode::Positional => {
            if cli.prompt_separator {
                args.push("--".to_string());
            }
            args.push(prompt_text.to_string());
        }
        PromptMode::Flag => {
            let pflag = cli.prompt_flag.as_deref().unwrap_or("-p");
            args.push(pflag.to_string());
            args.push(prompt_text.to_string());
        }
        PromptMode::FlagEquals => {
            let pflag = cli.prompt_flag.as_deref().unwrap_or("-p");
            args.push(format!("{pflag}={prompt_text}"));
        }
    }
}

pub fn build_coordinator_argv(
    descriptor: &AgentDescriptor,
    effective_model: Option<&str>,
    resume_id: Option<&str>,
    prompt_text: &str,
) -> Vec<String> {
    build_coordinator_argv_with_options(
        descriptor,
        effective_model,
        None,
        None,
        resume_id,
        prompt_text,
    )
}

pub fn build_coordinator_argv_with_options(
    descriptor: &AgentDescriptor,
    effective_model: Option<&str>,
    reasoning_effort: Option<&str>,
    permission_mode: Option<&str>,
    resume_id: Option<&str>,
    prompt_text: &str,
) -> Vec<String> {
    let Some(cli) = descriptor.cli.as_ref() else {
        return vec![prompt_text.to_string()];
    };
    let base = if cli.coordinator_args.is_empty() {
        cli.headless_args.as_slice()
    } else {
        cli.coordinator_args.as_slice()
    };
    let (pre_resume_flags, mut extra_flags) =
        permission_mode_flags(&descriptor.id, permission_mode, false, cli);
    let (resolved_model, effort_flags) =
        resolve_model_and_effort_flags(&descriptor.id, effective_model, reasoning_effort);
    extra_flags.extend(effort_flags);
    let mut args = Vec::new();
    append_non_interactive_args_with_pre_resume(
        &mut args,
        base,
        &pre_resume_flags,
        &extra_flags,
        cli,
        resolved_model.as_deref(),
        resume_id,
        prompt_text,
    );
    args
}

pub fn build_executor_argv(descriptor: &AgentDescriptor, opts: &ArgvOptions<'_>) -> Vec<String> {
    let bin = descriptor
        .binaries
        .first()
        .cloned()
        .unwrap_or_else(|| descriptor.id.clone());
    let Some(cli) = descriptor.cli.as_ref() else {
        return vec![bin, opts.prompt.to_string()];
    };

    let mut argv = vec![bin];
    let resume_id = opts
        .resume_session_id
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let (resolved_model, effort_flags) =
        resolve_model_and_effort_flags(&descriptor.id, opts.model, opts.reasoning_effort);
    let (pre_resume_flags, mut perm_flags) = permission_mode_flags(
        &descriptor.id,
        opts.permission_mode,
        opts.bypass_permissions,
        cli,
    );
    perm_flags.extend(effort_flags);

    match opts.surface.unwrap_or(LaunchSurface::Headless) {
        LaunchSurface::Coordinator => {
            let base = if cli.coordinator_args.is_empty() {
                cli.headless_args.as_slice()
            } else {
                cli.coordinator_args.as_slice()
            };
            append_non_interactive_args_with_pre_resume(
                &mut argv,
                base,
                &pre_resume_flags,
                &perm_flags,
                cli,
                resolved_model.as_deref(),
                resume_id,
                opts.prompt,
            );
        }
        LaunchSurface::Headless => {
            append_non_interactive_args_with_pre_resume(
                &mut argv,
                &cli.headless_args,
                &pre_resume_flags,
                &perm_flags,
                cli,
                resolved_model.as_deref(),
                resume_id,
                opts.prompt,
            );
        }
        LaunchSurface::Interactive => {
            argv.extend(pre_resume_flags);
            argv.extend(perm_flags);
            if let (Some(m), Some(flag)) = (resolved_model.as_deref(), cli.model_flag.as_deref()) {
                argv.push(flag.to_string());
                argv.push(m.to_string());
            }
            if let (Some(rid), Some(flag)) = (resume_id, cli.resume_flag.as_deref()) {
                argv.push(flag.to_string());
                argv.push(rid.to_string());
            }
            argv.push(opts.prompt.to_string());
        }
    }
    argv
}
