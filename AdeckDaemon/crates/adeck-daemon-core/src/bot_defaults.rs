//! Config-driven default Bot definitions and user-aware model allocation.
//!
//! All built-in Bot templates, structured task delegation rules, CLI affinity
//! weights, model tier keywords, per-CLI model preference lists, and local
//! evidence paths are loaded from `AdeckDaemon/assets/default-bots.json` (and
//! can be overridden at runtime via `<data_dir>/default-bots.json` or
//! `ADECK_DAEMON_DEFAULT_BOTS_CONFIG` without recompiling).

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{SystemTime, UNIX_EPOCH};

use adeck_agent_core::transcript_signals::{
    self, LiveModelCatalogSnapshot, LiveModelOption,
};
use serde::{Deserialize, Serialize};

use crate::adapters::CliAdapterRegistry;
use crate::models::BotDelegationRule;
use crate::store::RuntimeDefaults;

/// Canonical embedded default Bots & model-allocation configuration JSON.
pub const EMBEDDED_DEFAULT_BOTS_JSON: &str = include_str!("../../../assets/default-bots.json");

const MAX_DIR_ENTRIES_SCAN: usize = 64;

// -----------------------------------------------------------------------------
// Declarative Configuration Schema (`default-bots.json`)
// -----------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DefaultBotsConfig {
    pub schema_version: u32,
    #[serde(default)]
    pub bots: Vec<DefaultBotTemplate>,
    #[serde(default)]
    pub legacy_migration: LegacyBotMigrationConfig,
    #[serde(default)]
    pub model_allocation: ModelAllocationConfig,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DefaultBotTemplate {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub system_prompt: String,
    #[serde(default)]
    pub soul: String,
    #[serde(default)]
    pub default_target_id: Option<String>,
    /// Role profile key into `model_allocation.role_profiles` (e.g. `"coordinator"`, `"coding"`).
    #[serde(default)]
    pub role_profile: Option<String>,
    /// Default structured delegation rules seeded onto this Bot.
    #[serde(default)]
    pub delegation_rules: Vec<BotDelegationRule>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LegacyBotMigrationConfig {
    #[serde(default)]
    pub prune_untouched_bot_ids: Vec<String>,
    #[serde(default)]
    pub legacy_system_prompts: HashMap<String, String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ModelAllocationConfig {
    #[serde(default)]
    pub primary_drivers: Vec<String>,
    #[serde(default)]
    pub effort_capable_clis: Vec<String>,
    #[serde(default = "default_recent_window_days")]
    pub recent_activity_window_days: u64,
    #[serde(default)]
    pub scoring: ScoringConfig,
    #[serde(default)]
    pub tier_keywords: TierKeywordsConfig,
    #[serde(default)]
    pub assignment_order: Vec<String>,
    #[serde(default)]
    pub role_profiles: BTreeMap<String, RoleProfileConfig>,
    #[serde(default)]
    pub cli_model_preferences: BTreeMap<String, BTreeMap<String, Vec<String>>>,
    #[serde(default)]
    pub cli_local_evidence: BTreeMap<String, CliLocalEvidenceConfig>,
}

fn default_recent_window_days() -> u64 {
    30
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScoringConfig {
    #[serde(default = "default_recent_bonus")]
    pub recent_activity_bonus: i32,
    #[serde(default = "default_user_config_bonus")]
    pub user_config_bonus: i32,
    #[serde(default = "default_cli_bonus")]
    pub default_cli_bonus: i32,
    #[serde(default = "default_resume_bonus")]
    pub resume_support_bonus: i32,
    #[serde(default = "default_distinct_bonus")]
    pub distinct_cli_bonus: i32,
    #[serde(default = "default_fallback_affinity")]
    pub fallback_cli_affinity: i32,
}

fn default_recent_bonus() -> i32 {
    15
}
fn default_user_config_bonus() -> i32 {
    10
}
fn default_cli_bonus() -> i32 {
    8
}
fn default_resume_bonus() -> i32 {
    5
}
fn default_distinct_bonus() -> i32 {
    6
}
fn default_fallback_affinity() -> i32 {
    50
}

impl Default for ScoringConfig {
    fn default() -> Self {
        Self {
            recent_activity_bonus: default_recent_bonus(),
            user_config_bonus: default_user_config_bonus(),
            default_cli_bonus: default_cli_bonus(),
            resume_support_bonus: default_resume_bonus(),
            distinct_cli_bonus: default_distinct_bonus(),
            fallback_cli_affinity: default_fallback_affinity(),
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct TierKeywordsConfig {
    #[serde(default)]
    pub fast: Vec<String>,
    #[serde(default)]
    pub flagship: Vec<String>,
    #[serde(default)]
    pub flagship_exclude: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RoleProfileConfig {
    #[serde(default)]
    pub label: String,
    /// `"flagship"` or `"fast"`.
    #[serde(default)]
    pub preferred_tier: String,
    #[serde(default)]
    pub prefer_configured_model_if_tier_matches: bool,
    #[serde(default)]
    pub prefer_small_model_hint: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prefer_distinct_cli_from: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avoid_model_from_role: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preferred_reasoning_effort: Option<String>,
    #[serde(default)]
    pub effort_fallback_order: Vec<String>,
    #[serde(default)]
    pub cli_affinity: BTreeMap<String, i32>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct CliLocalEvidenceConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub home_override_env: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_home_subdir: Option<String>,
    #[serde(default)]
    pub config_files: Vec<String>,
    #[serde(default)]
    pub activity_dirs: Vec<String>,
}

static EMBEDDED_CONFIG: OnceLock<DefaultBotsConfig> = OnceLock::new();

/// Returns the canonical embedded `default-bots.json` configuration.
pub fn embedded_default_bots_config() -> &'static DefaultBotsConfig {
    EMBEDDED_CONFIG.get_or_init(|| {
        let parsed: DefaultBotsConfig = serde_json::from_str(EMBEDDED_DEFAULT_BOTS_JSON)
            .expect("embedded AdeckDaemon/assets/default-bots.json must be valid JSON");
        assert_eq!(
            parsed.schema_version, 1,
            "unsupported default-bots.json schema_version"
        );
        parsed
    })
}

/// Loads the effective `DefaultBotsConfig` with runtime override precedence:
/// 1. `ADECK_DAEMON_DEFAULT_BOTS_CONFIG` env path (if set and valid JSON)
/// 2. `<data_dir>/default-bots.json` (if present and valid JSON)
/// 3. Embedded `AdeckDaemon/assets/default-bots.json`
///
/// Returns `(config, source_descriptor)`.
pub fn load_default_bots_config(data_dir: Option<&Path>) -> (DefaultBotsConfig, String) {
    if let Ok(raw_env) = std::env::var("ADECK_DAEMON_DEFAULT_BOTS_CONFIG") {
        let trimmed = raw_env.trim();
        if !trimmed.is_empty() {
            let path = PathBuf::from(trimmed);
            if let Some(cfg) = read_config_file(&path) {
                return (cfg, format!("env:{}", path.display()));
            }
        }
    }

    if let Some(dir) = data_dir {
        let override_path = dir.join("default-bots.json");
        if override_path.is_file()
            && let Some(cfg) = read_config_file(&override_path)
        {
            return (cfg, format!("file:{}", override_path.display()));
        }
    }

    (embedded_default_bots_config().clone(), "embedded".to_string())
}

fn read_config_file(path: &Path) -> Option<DefaultBotsConfig> {
    let raw = std::fs::read_to_string(path).ok()?;
    match serde_json::from_str::<DefaultBotsConfig>(&raw) {
        Ok(cfg) if cfg.schema_version == 1 => Some(cfg),
        Ok(cfg) => {
            tracing::warn!(
                path = %path.display(),
                schema_version = cfg.schema_version,
                "ignoring default-bots.json with unsupported schema_version"
            );
            None
        }
        Err(err) => {
            tracing::warn!(
                path = %path.display(),
                error = %err,
                "failed to parse default-bots.json override; falling back to embedded defaults"
            );
            None
        }
    }
}

// -----------------------------------------------------------------------------
// User Environment Probing & Role-Based Model Allocation
// -----------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BotModelAssignment {
    pub executor: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reasoning_effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role_profile: Option<String>,
    pub reason: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct DefaultBotModelPlan {
    /// Assignments keyed by Bot ID from `default-bots.json` (e.g. `"assistant"`, `"coder"`).
    #[serde(default)]
    pub assignments: BTreeMap<String, BotModelAssignment>,
}

impl DefaultBotModelPlan {
    pub fn get(&self, bot_id: &str) -> Option<&BotModelAssignment> {
        self.assignments.get(bot_id)
    }

    pub fn is_empty(&self) -> bool {
        self.assignments.is_empty()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DetectedCliProfile {
    pub cli_id: String,
    pub installed: bool,
    pub has_user_config: bool,
    pub has_recent_activity: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recent_activity_epoch_secs: Option<u64>,
    pub supports_resume: bool,
    pub is_primary_driver: bool,
    #[serde(skip)]
    pub catalog: LiveModelCatalogSnapshot,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub configured_model_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub small_model_hint: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct UserEnvironmentProfile {
    pub clis: Vec<DetectedCliProfile>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub configured_default_cli: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub configured_default_model: Option<String>,
}

/// Probes the local host for installed CLI drivers, user config/auth markers,
/// recent session activity, and live model catalogs using declarative evidence
/// rules from `config`.
pub fn probe_user_environment(
    config: &DefaultBotsConfig,
    adapters: &CliAdapterRegistry,
    runtime_defaults: &RuntimeDefaults,
    env_default_cli: Option<&str>,
    home: &Path,
) -> UserEnvironmentProfile {
    let now_epoch_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let installed_ids = adapters.discover_local_installed();
    probe_user_environment_with_installed(
        config,
        adapters,
        &installed_ids,
        runtime_defaults,
        env_default_cli,
        home,
        now_epoch_secs,
    )
}

/// Testable variant accepting explicit installed CLI IDs and timestamp.
pub fn probe_user_environment_with_installed(
    config: &DefaultBotsConfig,
    adapters: &CliAdapterRegistry,
    installed_ids: &[String],
    runtime_defaults: &RuntimeDefaults,
    env_default_cli: Option<&str>,
    home: &Path,
    now_epoch_secs: u64,
) -> UserEnvironmentProfile {
    let alloc_cfg = &config.model_allocation;
    let recent_window_secs = alloc_cfg
        .recent_activity_window_days
        .saturating_mul(24 * 60 * 60);
    let configured_default_cli = runtime_defaults
        .default_coordinator_cli
        .as_deref()
        .or(env_default_cli)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|raw| adapters.agent_registry().canonical_id(raw));
    let configured_default_model = runtime_defaults
        .default_model
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);

    let mut clis = Vec::new();
    for raw_id in installed_ids {
        let cli_id = adapters.agent_registry().canonical_id(raw_id);
        let Some(adapter) = adapters.get(&cli_id) else {
            continue;
        };
        if !adapter.supports_headless {
            continue;
        }
        let catalog_key = catalog_lookup_id(&cli_id);
        let catalog = transcript_signals::load_live_model_catalog(catalog_key, None, home);
        let evidence = alloc_cfg
            .cli_local_evidence
            .get(&cli_id)
            .map(|ev_cfg| inspect_cli_evidence_from_config(ev_cfg, home))
            .unwrap_or_default();
        let has_catalog_config = catalog.configured_model_id.is_some();
        let has_user_config = evidence.has_user_config || has_catalog_config;
        let has_recent_activity = evidence
            .latest_mtime_secs
            .is_some_and(|ts| now_epoch_secs.saturating_sub(ts) <= recent_window_secs);
        let small_model_hint = read_small_model_hint(&cli_id, alloc_cfg, home);
        let is_primary_driver = alloc_cfg
            .primary_drivers
            .iter()
            .any(|d| d.eq_ignore_ascii_case(&cli_id));

        clis.push(DetectedCliProfile {
            configured_model_id: catalog.configured_model_id.clone(),
            is_primary_driver,
            supports_resume: adapter.supports_resume,
            cli_id,
            installed: true,
            has_user_config,
            has_recent_activity,
            recent_activity_epoch_secs: evidence.latest_mtime_secs,
            catalog,
            small_model_hint,
        });
    }

    UserEnvironmentProfile {
        clis,
        configured_default_cli,
        configured_default_model,
    }
}

/// Computes config-driven, role-differentiated model assignments for every
/// configured default Bot that declares a `role_profile` in `config`.
pub fn recommend_default_bot_assignments(
    config: &DefaultBotsConfig,
    profile: &UserEnvironmentProfile,
) -> DefaultBotModelPlan {
    let installed: Vec<&DetectedCliProfile> =
        profile.clis.iter().filter(|c| c.installed).collect();
    if installed.is_empty() {
        return DefaultBotModelPlan::default();
    }

    let alloc_cfg = &config.model_allocation;
    let default_cli = profile
        .configured_default_cli
        .as_deref()
        .map(canonical_cli_key);

    // Tier 1: CLIs with verified local config/auth, recent session activity, or
    // explicit user selection. Never assign an unconfigured binary when a
    // configured/active CLI is available.
    let verified: Vec<&DetectedCliProfile> = installed
        .iter()
        .copied()
        .filter(|c| {
            c.has_user_config
                || c.has_recent_activity
                || default_cli.as_deref() == Some(c.cli_id.as_str())
        })
        .collect();
    let pool = if !verified.is_empty() {
        verified
    } else {
        installed
    };

    // Prefer declared primary drivers whenever at least one is available.
    let primary_pool: Vec<&DetectedCliProfile> =
        pool.iter().copied().filter(|c| c.is_primary_driver).collect();
    let candidate_pool = if !primary_pool.is_empty() {
        primary_pool
    } else {
        pool
    };

    // Narrow to recently active candidates (plus explicit configured default CLI)
    // whenever any candidate has recent usage, preventing stale expired configs.
    let active_pool: Vec<&DetectedCliProfile> = candidate_pool
        .iter()
        .copied()
        .filter(|c| {
            c.has_recent_activity || default_cli.as_deref() == Some(c.cli_id.as_str())
        })
        .collect();
    let effective_pool = if !active_pool.is_empty() {
        active_pool
    } else {
        candidate_pool
    };

    // Resolve assignments per role profile in configured `assignment_order`
    // (e.g. "coding" before "coordinator" so coordinator can avoid duplicating
    // coding's model when both share a single CLI).
    let mut role_order: Vec<String> = alloc_cfg.assignment_order.clone();
    for role_key in alloc_cfg.role_profiles.keys() {
        if !role_order.iter().any(|r| r == role_key) {
            role_order.push(role_key.clone());
        }
    }

    let mut role_assignments: HashMap<String, BotModelAssignment> = HashMap::new();
    for role_key in &role_order {
        let Some(role_cfg) = alloc_cfg.role_profiles.get(role_key) else {
            continue;
        };
        let distinct_from_cli = role_cfg
            .prefer_distinct_cli_from
            .as_deref()
            .and_then(|peer_role| role_assignments.get(peer_role))
            .map(|a| a.executor.as_str());

        let Some(chosen_cli) = effective_pool.iter().copied().max_by(|a, b| {
            compare_cli_for_role(
                a,
                b,
                role_cfg,
                &alloc_cfg.scoring,
                default_cli.as_deref(),
                distinct_from_cli,
            )
        }) else {
            continue;
        };

        let avoid_model = role_cfg
            .avoid_model_from_role
            .as_deref()
            .and_then(|peer_role| role_assignments.get(peer_role))
            .filter(|peer_assign| peer_assign.executor == chosen_cli.cli_id)
            .and_then(|peer_assign| peer_assign.model.as_deref());

        let assignment = build_assignment_for_role(
            alloc_cfg,
            role_key,
            role_cfg,
            chosen_cli,
            avoid_model,
            profile,
        );
        role_assignments.insert(role_key.clone(), assignment);
    }

    let mut plan = DefaultBotModelPlan::default();
    for bot in &config.bots {
        if let Some(role_key) = bot.role_profile.as_deref()
            && let Some(assign) = role_assignments.get(role_key)
        {
            plan.assignments.insert(bot.id.clone(), assign.clone());
        }
    }
    plan
}

fn compare_cli_for_role(
    a: &DetectedCliProfile,
    b: &DetectedCliProfile,
    role_cfg: &RoleProfileConfig,
    scoring: &ScoringConfig,
    default_cli: Option<&str>,
    distinct_from_cli: Option<&str>,
) -> std::cmp::Ordering {
    let score_a = score_cli_for_role(a, role_cfg, scoring, default_cli, distinct_from_cli);
    let score_b = score_cli_for_role(b, role_cfg, scoring, default_cli, distinct_from_cli);
    score_a
        .cmp(&score_b)
        .then_with(|| a.recent_activity_epoch_secs.cmp(&b.recent_activity_epoch_secs))
        .then_with(|| b.cli_id.cmp(&a.cli_id))
}

fn score_cli_for_role(
    cli: &DetectedCliProfile,
    role_cfg: &RoleProfileConfig,
    scoring: &ScoringConfig,
    default_cli: Option<&str>,
    distinct_from_cli: Option<&str>,
) -> i32 {
    let base = role_cfg
        .cli_affinity
        .get(&cli.cli_id)
        .copied()
        .unwrap_or(scoring.fallback_cli_affinity);
    let mut score = base;
    if cli.has_recent_activity {
        score += scoring.recent_activity_bonus;
    }
    if cli.has_user_config {
        score += scoring.user_config_bonus;
    }
    if default_cli == Some(cli.cli_id.as_str()) {
        score += scoring.default_cli_bonus;
    }
    if cli.supports_resume {
        score += scoring.resume_support_bonus;
    }
    if let Some(peer_cli) = distinct_from_cli
        && cli.cli_id != peer_cli
        && (cli.has_user_config || cli.has_recent_activity)
    {
        score += scoring.distinct_cli_bonus;
    }
    score
}

fn build_assignment_for_role(
    alloc_cfg: &ModelAllocationConfig,
    role_key: &str,
    role_cfg: &RoleProfileConfig,
    cli: &DetectedCliProfile,
    avoid_model: Option<&str>,
    profile: &UserEnvironmentProfile,
) -> BotModelAssignment {
    let options = effective_catalog_options(cli);
    let configured = cli
        .configured_model_id
        .as_deref()
        .or_else(|| {
            if profile
                .configured_default_cli
                .as_deref()
                .map(canonical_cli_key)
                .as_deref()
                == Some(cli.cli_id.as_str())
            {
                profile.configured_default_model.as_deref()
            } else {
                None
            }
        })
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("default"));

    let chosen_option = select_model_option(
        alloc_cfg,
        role_key,
        role_cfg,
        cli,
        &options,
        configured,
        avoid_model,
    );
    let model_id = chosen_option.as_ref().map(|o| o.id.clone());
    let effort = select_reasoning_effort(alloc_cfg, role_cfg, cli, chosen_option.as_ref());

    let role_label = if role_cfg.label.trim().is_empty() {
        role_key
    } else {
        role_cfg.label.trim()
    };
    let model_summary = model_id.as_deref().unwrap_or("cli-default");
    let reason = match effort.as_deref() {
        Some(eff) => format!(
            "Auto-assigned {role_label} profile: {} / {model_summary} ({eff})",
            cli.cli_id
        ),
        None => format!(
            "Auto-assigned {role_label} profile: {} / {model_summary}",
            cli.cli_id
        ),
    };

    BotModelAssignment {
        executor: cli.cli_id.clone(),
        model: model_id,
        reasoning_effort: effort,
        role_profile: Some(role_key.to_string()),
        reason,
    }
}

fn effective_catalog_options(cli: &DetectedCliProfile) -> Vec<LiveModelOption> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    let mut push_opt = |opt: LiveModelOption| {
        let trimmed = opt.id.trim();
        if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("default") {
            return;
        }
        if seen.insert(trimmed.to_ascii_lowercase()) {
            out.push(opt);
        }
    };
    for opt in &cli.catalog.options {
        push_opt(opt.clone());
    }
    for preset in transcript_signals::static_presets(catalog_lookup_id(&cli.cli_id)) {
        push_opt(preset);
    }
    out
}

fn matches_avoid(candidate_id: &str, avoid_model: Option<&str>) -> bool {
    avoid_model.is_some_and(|a| candidate_id.eq_ignore_ascii_case(a))
}

fn find_matching_option<'a>(
    options: &'a [LiveModelOption],
    avoid_model: Option<&str>,
    predicate: impl Fn(&LiveModelOption) -> bool,
) -> Option<&'a LiveModelOption> {
    options
        .iter()
        .find(|o| !matches_avoid(&o.id, avoid_model) && predicate(o))
}

fn matches_tier(model_id: &str, tier: &str, kw: &TierKeywordsConfig) -> bool {
    let lower = model_id.to_ascii_lowercase();
    match tier.trim().to_ascii_lowercase().as_str() {
        "fast" => kw
            .fast
            .iter()
            .any(|k| !k.is_empty() && lower.contains(&k.to_ascii_lowercase())),
        "flagship" => {
            if kw
                .flagship_exclude
                .iter()
                .any(|k| !k.is_empty() && lower.contains(&k.to_ascii_lowercase()))
            {
                return false;
            }
            kw.flagship
                .iter()
                .any(|k| !k.is_empty() && lower.contains(&k.to_ascii_lowercase()))
        }
        _ => false,
    }
}

fn select_model_option(
    alloc_cfg: &ModelAllocationConfig,
    role_key: &str,
    role_cfg: &RoleProfileConfig,
    cli: &DetectedCliProfile,
    options: &[LiveModelOption],
    configured: Option<&str>,
    avoid_model: Option<&str>,
) -> Option<LiveModelOption> {
    if options.is_empty() {
        return configured
            .filter(|c| !matches_avoid(c, avoid_model))
            .map(|c| LiveModelOption {
                id: c.to_string(),
                display_name: c.to_string(),
                subtitle: c.to_string(),
                group: "primary".to_string(),
                supported_efforts: None,
            });
    }

    let find_exact = |target: &str| {
        find_matching_option(options, avoid_model, |o| o.id.eq_ignore_ascii_case(target))
    };

    // 1. Honor explicit small_model hint (e.g. OpenCode `small_model`) for fast/coordinator roles.
    if role_cfg.prefer_small_model_hint
        && let Some(hint) = cli.small_model_hint.as_deref()
        && let Some(matched) = find_exact(hint)
    {
        return Some(matched.clone());
    }

    // 2. Honor user's configured model for this CLI when it fits the role's tier
    //    (or when the CLI declares no static preference list, e.g. OpenCode).
    let cli_prefs = alloc_cfg
        .cli_model_preferences
        .get(&cli.cli_id)
        .and_then(|m| m.get(role_key));
    let has_cli_prefs = cli_prefs.is_some_and(|p| !p.is_empty());

    if let Some(cfg_model) = configured
        && ((role_cfg.prefer_configured_model_if_tier_matches
            && matches_tier(cfg_model, &role_cfg.preferred_tier, &alloc_cfg.tier_keywords)
            && !cfg_model.to_ascii_lowercase().contains("[1m]"))
            || (!has_cli_prefs && !role_cfg.prefer_small_model_hint))
        && let Some(matched) = find_exact(cfg_model)
    {
        return Some(matched.clone());
    }

    // 3. Match configured per-CLI ordered preferences (exact match first, then substring).
    if let Some(prefs) = cli_prefs {
        for pref in prefs {
            if let Some(matched) = find_exact(pref) {
                return Some(matched.clone());
            }
        }
        for pref in prefs {
            let needle = pref.to_ascii_lowercase();
            if let Some(matched) = find_matching_option(options, avoid_model, |o| {
                let lower = o.id.to_ascii_lowercase();
                lower.contains(&needle) && !lower.contains("[1m]")
            }) {
                return Some(matched.clone());
            }
        }
    }

    // 4. Match any live catalog option fitting the configured tier keywords.
    if !role_cfg.preferred_tier.trim().is_empty()
        && let Some(matched) = find_matching_option(options, avoid_model, |o| {
            matches_tier(&o.id, &role_cfg.preferred_tier, &alloc_cfg.tier_keywords)
                && !o.id.to_ascii_lowercase().contains("[1m]")
        })
    {
        return Some(matched.clone());
    }

    // 5. Pick any model distinct from `avoid_model`, or finally the first option.
    if let Some(distinct) = find_matching_option(options, avoid_model, |_| true) {
        return Some(distinct.clone());
    }
    options.first().cloned()
}

fn select_reasoning_effort(
    alloc_cfg: &ModelAllocationConfig,
    role_cfg: &RoleProfileConfig,
    cli: &DetectedCliProfile,
    model: Option<&LiveModelOption>,
) -> Option<String> {
    let cli_supports_effort = alloc_cfg
        .effort_capable_clis
        .iter()
        .any(|c| c.eq_ignore_ascii_case(&cli.cli_id));
    if !cli_supports_effort {
        return None;
    }

    let desired = role_cfg
        .preferred_reasoning_effort
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())?;

    if let Some(supported) = model.and_then(|m| m.supported_efforts.as_ref()) {
        if supported.is_empty() {
            return None;
        }
        if supported.iter().any(|e| e.eq_ignore_ascii_case(desired)) {
            return Some(desired.to_string());
        }
        for cand in &role_cfg.effort_fallback_order {
            if supported.iter().any(|e| e.eq_ignore_ascii_case(cand)) {
                return Some(cand.clone());
            }
        }
        return supported.first().cloned();
    }

    Some(desired.to_string())
}

fn catalog_lookup_id(cli_id: &str) -> &str {
    match cli_id {
        "antigravity" => "agy",
        other => other,
    }
}

fn canonical_cli_key(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        "claude" | "claude-code" | "claude_code" => "claude".to_string(),
        "codex" => "codex".to_string(),
        "cursor" | "cursor-cli" | "cursor_cli" | "cursor-agent" => "cursor".to_string(),
        "traecli" | "traex" | "trae-cli" | "trae" => "traecli".to_string(),
        "antigravity" | "agy" | "google-antigravity" | "antigravity-cli" => {
            "antigravity".to_string()
        }
        "gemini" | "gemini-cli" => "gemini".to_string(),
        "opencode" | "open-code" => "opencode".to_string(),
        other => other.to_string(),
    }
}

// -----------------------------------------------------------------------------
// Config-Driven Bounded Local CLI Evidence Probing
// -----------------------------------------------------------------------------

#[derive(Debug, Default)]
struct LocalCliEvidence {
    has_user_config: bool,
    latest_mtime_secs: Option<u64>,
}

impl LocalCliEvidence {
    fn check_config(&mut self, path: PathBuf) {
        if path.is_file() {
            self.has_user_config = true;
            if let Some(ts) = file_mtime_epoch_secs(&path) {
                self.latest_mtime_secs =
                    Some(self.latest_mtime_secs.map_or(ts, |prev| prev.max(ts)));
            }
        }
    }

    fn check_activity_dir(&mut self, dir: PathBuf) {
        if let Some(ts) = bounded_dir_latest_mtime_secs(&dir) {
            self.has_user_config = true;
            self.latest_mtime_secs =
                Some(self.latest_mtime_secs.map_or(ts, |prev| prev.max(ts)));
        }
    }
}

fn inspect_cli_evidence_from_config(
    ev_cfg: &CliLocalEvidenceConfig,
    home: &Path,
) -> LocalCliEvidence {
    let base = match (
        ev_cfg.default_home_subdir.as_deref(),
        ev_cfg.home_override_env.as_deref(),
    ) {
        (Some(subdir), Some(env_key)) => resolve_home_subdir(home, subdir, env_key),
        (Some(subdir), None) => home.join(subdir),
        _ => home.to_path_buf(),
    };

    let mut evidence = LocalCliEvidence::default();
    for rel in &ev_cfg.config_files {
        evidence.check_config(base.join(rel));
    }
    for rel in &ev_cfg.activity_dirs {
        evidence.check_activity_dir(base.join(rel));
    }
    evidence
}

fn read_small_model_hint(
    cli_id: &str,
    alloc_cfg: &ModelAllocationConfig,
    home: &Path,
) -> Option<String> {
    let ev_cfg = alloc_cfg.cli_local_evidence.get(cli_id)?;
    for rel in &ev_cfg.config_files {
        if !rel.ends_with(".json") {
            continue;
        }
        let path = home.join(rel);
        let Ok(raw) = std::fs::read(&path) else {
            continue;
        };
        let Ok(val) = serde_json::from_slice::<serde_json::Value>(&raw) else {
            continue;
        };
        if let Some(small) = val
            .get("small_model")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return Some(small.to_string());
        }
    }
    None
}

fn resolve_home_subdir(default_home: &Path, subdir: &str, env_key: &str) -> PathBuf {
    let user_home = std::env::var("HOME").ok().map(PathBuf::from);
    if let Some(ref uh) = user_home
        && same_path(default_home, uh)
        && let Ok(env) = std::env::var(env_key)
    {
        let trimmed = env.trim();
        if !trimmed.is_empty() {
            if trimmed == "~" {
                return uh.clone();
            }
            if let Some(rest) = trimmed.strip_prefix("~/") {
                return uh.join(rest);
            }
            return PathBuf::from(trimmed);
        }
    }
    default_home.join(subdir)
}

fn same_path(a: &Path, b: &Path) -> bool {
    if a == b {
        return true;
    }
    match (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
        (Ok(ca), Ok(cb)) => ca == cb,
        _ => false,
    }
}

fn file_mtime_epoch_secs(path: &Path) -> Option<u64> {
    let meta = std::fs::metadata(path).ok()?;
    let modified = meta.modified().ok()?;
    modified
        .duration_since(UNIX_EPOCH)
        .ok()
        .map(|d| d.as_secs())
}

fn bounded_dir_latest_mtime_secs(dir: &Path) -> Option<u64> {
    let entries = std::fs::read_dir(dir).ok()?;
    let mut latest: Option<u64> = None;
    let mut count = 0usize;
    for entry in entries.flatten().take(MAX_DIR_ENTRIES_SCAN) {
        count += 1;
        if let Ok(meta) = entry.metadata()
            && let Ok(modified) = meta.modified()
            && let Ok(dur) = modified.duration_since(UNIX_EPOCH)
        {
            let ts = dur.as_secs();
            latest = Some(latest.map_or(ts, |prev| prev.max(ts)));
        }
    }
    if count == 0 {
        None
    } else {
        latest.or_else(|| file_mtime_epoch_secs(dir))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg() -> &'static DefaultBotsConfig {
        embedded_default_bots_config()
    }

    fn make_cli(
        cli_id: &str,
        has_user_config: bool,
        has_recent_activity: bool,
        recent_ts: Option<u64>,
        configured_model: Option<&str>,
        options: Vec<LiveModelOption>,
    ) -> DetectedCliProfile {
        DetectedCliProfile {
            cli_id: cli_id.to_string(),
            installed: true,
            has_user_config,
            has_recent_activity,
            recent_activity_epoch_secs: recent_ts,
            supports_resume: cli_id != "gemini",
            is_primary_driver: cfg()
                .model_allocation
                .primary_drivers
                .iter()
                .any(|d| d == cli_id),
            catalog: LiveModelCatalogSnapshot {
                options,
                configured_model_id: configured_model.map(ToString::to_string),
                ..Default::default()
            },
            configured_model_id: configured_model.map(ToString::to_string),
            small_model_hint: None,
        }
    }

    fn opt(id: &str) -> LiveModelOption {
        LiveModelOption {
            id: id.to_string(),
            display_name: id.to_string(),
            subtitle: id.to_string(),
            group: "primary".to_string(),
            supported_efforts: None,
        }
    }

    #[test]
    fn embedded_config_defines_only_assistant_and_coder_with_delegation_rule() {
        let c = cfg();
        let ids: Vec<&str> = c.bots.iter().map(|b| b.id.as_str()).collect();
        assert_eq!(ids, vec!["assistant", "coder"]);
        let assistant = &c.bots[0];
        assert_eq!(assistant.delegation_rules.len(), 1);
        assert_eq!(assistant.delegation_rules[0].target_bot_id, "coder");
        assert!(assistant.delegation_rules[0].enabled);
    }

    #[test]
    fn data_dir_default_bots_json_overrides_embedded_config() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-default-bots-override-{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&tmp).unwrap();
        let mut custom = cfg().clone();
        custom.model_allocation.cli_model_preferences.insert(
            "claude".to_string(),
            BTreeMap::from([
                ("coding".to_string(), vec!["fable".to_string()]),
                ("coordinator".to_string(), vec!["haiku".to_string()]),
            ]),
        );
        std::fs::write(
            tmp.join("default-bots.json"),
            serde_json::to_string_pretty(&custom).unwrap(),
        )
        .unwrap();

        let (loaded, source) = load_default_bots_config(Some(&tmp));
        assert!(source.starts_with("file:"));
        let profile = UserEnvironmentProfile {
            clis: vec![make_cli("claude", true, true, Some(1000), None, vec![])],
            configured_default_cli: None,
            configured_default_model: None,
        };
        let plan = recommend_default_bot_assignments(&loaded, &profile);
        assert_eq!(plan.get("assistant").unwrap().model.as_deref(), Some("haiku"));
        assert_eq!(plan.get("coder").unwrap().model.as_deref(), Some("fable"));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn single_claude_user_gets_sonnet_for_assistant_and_opus_for_coder() {
        let profile = UserEnvironmentProfile {
            clis: vec![make_cli("claude", true, true, Some(1000), Some("opus"), vec![])],
            configured_default_cli: None,
            configured_default_model: None,
        };
        let plan = recommend_default_bot_assignments(cfg(), &profile);
        let assistant = plan.get("assistant").expect("assistant assignment");
        let coder = plan.get("coder").expect("coder assignment");

        assert_eq!(assistant.executor, "claude");
        assert_eq!(assistant.model.as_deref(), Some("sonnet"));
        assert_eq!(assistant.reasoning_effort.as_deref(), Some("medium"));

        assert_eq!(coder.executor, "claude");
        assert_eq!(coder.model.as_deref(), Some("opus"));
        assert_eq!(coder.reasoning_effort.as_deref(), Some("high"));
        assert_ne!(assistant.model, coder.model);
    }

    #[test]
    fn single_codex_user_gets_mini_for_assistant_and_flagship_codex_for_coder() {
        let profile = UserEnvironmentProfile {
            clis: vec![make_cli(
                "codex",
                true,
                true,
                Some(2000),
                Some("gpt-5.4"),
                vec![opt("gpt-5.4"), opt("gpt-5.4-mini"), opt("gpt-5.3-codex")],
            )],
            configured_default_cli: None,
            configured_default_model: None,
        };
        let plan = recommend_default_bot_assignments(cfg(), &profile);
        let assistant = plan.get("assistant").unwrap();
        let coder = plan.get("coder").unwrap();

        assert_eq!(assistant.executor, "codex");
        assert_eq!(assistant.model.as_deref(), Some("gpt-5.4-mini"));
        assert_eq!(assistant.reasoning_effort.as_deref(), Some("medium"));

        assert_eq!(coder.executor, "codex");
        assert_eq!(coder.model.as_deref(), Some("gpt-5.4"));
        assert_eq!(coder.reasoning_effort.as_deref(), Some("high"));
    }

    #[test]
    fn active_claude_and_codex_user_splits_assistant_and_coder_across_clis() {
        let profile = UserEnvironmentProfile {
            clis: vec![
                make_cli("claude", true, true, Some(2000), Some("sonnet"), vec![]),
                make_cli(
                    "codex",
                    true,
                    true,
                    Some(2000),
                    Some("gpt-5.3-codex"),
                    vec![opt("gpt-5.3-codex"), opt("gpt-5-mini")],
                ),
            ],
            configured_default_cli: None,
            configured_default_model: None,
        };
        let plan = recommend_default_bot_assignments(cfg(), &profile);
        let assistant = plan.get("assistant").unwrap();
        let coder = plan.get("coder").unwrap();

        assert_eq!(assistant.executor, "claude");
        assert_eq!(assistant.model.as_deref(), Some("sonnet"));
        assert_eq!(assistant.reasoning_effort.as_deref(), Some("medium"));

        assert_eq!(coder.executor, "codex");
        assert_eq!(coder.model.as_deref(), Some("gpt-5.3-codex"));
        assert_eq!(coder.reasoning_effort.as_deref(), Some("high"));
    }

    #[test]
    fn unconfigured_extra_cli_is_ignored_when_user_only_uses_claude() {
        let profile = UserEnvironmentProfile {
            clis: vec![
                make_cli("claude", true, true, Some(2000), None, vec![]),
                make_cli("codex", false, false, None, None, vec![]),
                make_cli("gemini", false, false, None, None, vec![]),
            ],
            configured_default_cli: None,
            configured_default_model: None,
        };
        let plan = recommend_default_bot_assignments(cfg(), &profile);
        let assistant = plan.get("assistant").unwrap();
        let coder = plan.get("coder").unwrap();

        assert_eq!(assistant.executor, "claude");
        assert_eq!(assistant.model.as_deref(), Some("sonnet"));
        assert_eq!(coder.executor, "claude");
        assert_eq!(coder.model.as_deref(), Some("opus"));
    }

    #[test]
    fn antigravity_only_user_gets_carbon_and_neon_with_supported_efforts() {
        let profile = UserEnvironmentProfile {
            clis: vec![make_cli("antigravity", true, true, Some(3000), None, vec![])],
            configured_default_cli: None,
            configured_default_model: None,
        };
        let plan = recommend_default_bot_assignments(cfg(), &profile);
        let assistant = plan.get("assistant").unwrap();
        let coder = plan.get("coder").unwrap();

        assert_eq!(assistant.executor, "antigravity");
        assert_eq!(assistant.model.as_deref(), Some("gemini-4-carbon"));
        assert_eq!(assistant.reasoning_effort.as_deref(), Some("medium"));

        assert_eq!(coder.executor, "antigravity");
        assert_eq!(coder.model.as_deref(), Some("gemini-4-neon"));
        assert_eq!(coder.reasoning_effort.as_deref(), Some("high"));
    }

    #[test]
    fn gemini_only_user_gets_flash_for_assistant_and_pro_for_coder() {
        let profile = UserEnvironmentProfile {
            clis: vec![make_cli("gemini", true, true, Some(3000), None, vec![])],
            configured_default_cli: None,
            configured_default_model: None,
        };
        let plan = recommend_default_bot_assignments(cfg(), &profile);
        let assistant = plan.get("assistant").unwrap();
        let coder = plan.get("coder").unwrap();

        assert_eq!(assistant.executor, "gemini");
        assert_eq!(assistant.model.as_deref(), Some("gemini-2.5-flash"));
        assert_eq!(assistant.reasoning_effort, None);

        assert_eq!(coder.executor, "gemini");
        assert_eq!(coder.model.as_deref(), Some("gemini-2.5-pro"));
        assert_eq!(coder.reasoning_effort, None);
    }

    #[test]
    fn opencode_uses_small_model_for_assistant_and_primary_for_coder() {
        let mut oc = make_cli(
            "opencode",
            true,
            true,
            Some(3000),
            Some("anthropic/claude-opus-4"),
            vec![
                opt("anthropic/claude-opus-4"),
                opt("anthropic/claude-haiku-4"),
            ],
        );
        oc.small_model_hint = Some("anthropic/claude-haiku-4".to_string());
        let profile = UserEnvironmentProfile {
            clis: vec![oc],
            configured_default_cli: None,
            configured_default_model: None,
        };
        let plan = recommend_default_bot_assignments(cfg(), &profile);
        let assistant = plan.get("assistant").unwrap();
        let coder = plan.get("coder").unwrap();

        assert_eq!(assistant.executor, "opencode");
        assert_eq!(assistant.model.as_deref(), Some("anthropic/claude-haiku-4"));
        assert_eq!(coder.executor, "opencode");
        assert_eq!(coder.model.as_deref(), Some("anthropic/claude-opus-4"));
    }

    #[test]
    fn traecli_user_gets_turbo_for_assistant_and_sol_for_coder() {
        let profile = UserEnvironmentProfile {
            clis: vec![make_cli("traecli", true, true, Some(3000), None, vec![])],
            configured_default_cli: None,
            configured_default_model: None,
        };
        let plan = recommend_default_bot_assignments(cfg(), &profile);
        let assistant = plan.get("assistant").unwrap();
        let coder = plan.get("coder").unwrap();

        assert_eq!(assistant.executor, "traecli");
        assert_eq!(assistant.model.as_deref(), Some("Seed-2.1-Turbo"));
        assert_eq!(coder.executor, "traecli");
        assert_eq!(coder.model.as_deref(), Some("GPT-5.6-Sol"));
        assert_ne!(assistant.model, coder.model);
    }

    #[test]
    fn probe_reads_isolated_home_configs_and_assigns_models() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-bot-defaults-probe-{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(tmp.join(".codex")).unwrap();
        std::fs::write(
            tmp.join(".codex/config.toml"),
            "model = \"gpt-5.4\"\nmodel_reasoning_effort = \"high\"\n",
        )
        .unwrap();
        std::fs::write(
            tmp.join(".codex/models_cache.json"),
            r#"{"models":[{"slug":"gpt-5.4","display_name":"GPT-5.4","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"}]},{"slug":"gpt-5.4-mini","display_name":"GPT-5.4 Mini","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"}]}]}"#,
        )
        .unwrap();

        let adapters = CliAdapterRegistry::load_embedded().unwrap();
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs();
        let env = probe_user_environment_with_installed(
            cfg(),
            &adapters,
            &["claude".to_string(), "codex".to_string()],
            &RuntimeDefaults::default(),
            None,
            &tmp,
            now,
        );
        let plan = recommend_default_bot_assignments(cfg(), &env);
        let assistant = plan.get("assistant").unwrap();
        let coder = plan.get("coder").unwrap();
        assert_eq!(assistant.executor, "codex");
        assert_eq!(assistant.model.as_deref(), Some("gpt-5.4-mini"));
        assert_eq!(assistant.reasoning_effort.as_deref(), Some("medium"));
        assert_eq!(coder.executor, "codex");
        assert_eq!(coder.model.as_deref(), Some("gpt-5.4"));
        assert_eq!(coder.reasoning_effort.as_deref(), Some("high"));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn empty_installed_list_returns_no_assignments() {
        let plan = recommend_default_bot_assignments(cfg(), &UserEnvironmentProfile::default());
        assert!(plan.is_empty());
    }
}
