//! Cross-platform floating guidance bubble state machine, catalog, and JSON
//! persistence contract shared by macOS (`Desktop/AdeckDeskCore`), iOS
//! (`adeck-remote-core-ffi`), future Windows/Linux desktop clients, and Web.
//!
//! All UI rendering remains native to each platform; this module owns:
//! - Bubble taxonomy (`BubbleType`, `BubblePriority`, `BubbleSurfaceScope`, `BubblePlatform`)
//! - Declarative appearance timing schedules (`BubbleTimingSchedule`)
//! - Priority arbitration (P0 guaranteed on trigger & preempts P1; P1 gated by
//!   install age and strictly capped to at most ONE presentation per app session)
//! - Pre-emptive & retroactive permanent graduation (if the user has ever
//!   triggered or satisfied a bubble's condition before, it never appears again)
//! - Standardized 3-action transitions (`EntryTriggered`, `Dismissed`, `NeverShowAgain`)

use std::collections::{BTreeMap, BTreeSet, HashMap};

use serde::{Deserialize, Serialize};

pub const FLOATING_BUBBLE_STATE_SCHEMA_VERSION: u32 = 1;
pub const MILLIS_PER_DAY: i64 = 86_400_000;

// ---------------------------------------------------------------------------
// Canonical Built-in Bubble IDs
// ---------------------------------------------------------------------------

pub const BUBBLE_BOT_MENTION: &str = "bot_mention";
pub const BUBBLE_RESUME_QUICK_RECALL: &str = "resume_quick_recall";
pub const BUBBLE_AGENT_HOOKS: &str = "agent_hooks";
pub const BUBBLE_REMOTE_SSH_INJECT: &str = "remote_ssh_inject";
pub const BUBBLE_INLINE_REVIEW_ANNOTATION: &str = "inline_review_annotation";
pub const BUBBLE_VISUAL_AGENT: &str = "visual_agent";
pub const BUBBLE_QUICK_PALETTE_SEARCH: &str = "quick_palette_search";
pub const BUBBLE_TERMINAL_TABLE_COPY: &str = "terminal_table_copy";
pub const BUBBLE_COMMAND_PALETTE_SEARCH: &str = "command_palette_search";
pub const BUBBLE_ACCOUNT_SIGN_IN: &str = "account_sign_in";

// ---------------------------------------------------------------------------
// Taxonomy & Declarative Timing Configuration
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BubblePlatform {
    Macos,
    Windows,
    Linux,
    Ios,
    Web,
}

impl BubblePlatform {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "macos" | "mac" | "darwin" => Some(Self::Macos),
            "windows" | "win" => Some(Self::Windows),
            "linux" => Some(Self::Linux),
            "ios" | "ipados" => Some(Self::Ios),
            "web" => Some(Self::Web),
            _ => None,
        }
    }
}

/// Semantic category of a floating bubble. Extensible without changing the
/// scheduler or persistence contract.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BubbleType {
    /// Action-oriented notification bubble guiding the user to an entry point.
    Guidance,
}

/// Priority tier governing scheduling, session caps, and preemption.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BubblePriority {
    /// Critical notification: guaranteed to appear when triggered, bypasses
    /// install-age gating and P1 per-session cap, and preempts visible P1.
    P0 = 0,
    /// Standard feature discovery: install-age gated and strictly capped to
    /// at most ONE P1 presentation across the entire app launch session.
    P1 = 1,
}

/// Surface scope restricting where a bubble is allowed to appear.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BubbleSurfaceScope {
    /// Strictly raw terminal surfaces only (never Bots, Visual Agent, or secondary pages).
    TerminalOnly,
    /// Main desktop workspace (raw terminal or Visual Agent canvas), suppressed on
    /// Bots UI, secondary preview pages, and blocking overlays.
    Workspace,
    /// Secondary page on-demand scope: ONLY shown after opening a supported File
    /// Preview or Diff Review page.
    CodeOrDiffPreview,
    /// Mobile main workspace scope (future iOS native UI).
    MobileWorkspace,
    /// Mobile terminal scope (future iOS native UI).
    MobileTerminal,
}

/// The currently active user-facing surface reported by the client host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BubbleActiveSurface {
    RawTerminal,
    VisualAgent,
    CodeOrDiffPreview,
    BotsWorkspace,
    OtherOverlay,
    MobileWorkspace,
    MobileTerminal,
}

impl BubbleActiveSurface {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "raw_terminal" | "terminal" => Some(Self::RawTerminal),
            "visual_agent" | "visual" => Some(Self::VisualAgent),
            "code_or_diff_preview" | "preview" | "diff_preview" => Some(Self::CodeOrDiffPreview),
            "bots_workspace" | "bots" => Some(Self::BotsWorkspace),
            "other_overlay" | "overlay" => Some(Self::OtherOverlay),
            "mobile_workspace" => Some(Self::MobileWorkspace),
            "mobile_terminal" => Some(Self::MobileTerminal),
            _ => None,
        }
    }
}

impl BubbleSurfaceScope {
    pub fn matches(self, active: BubbleActiveSurface) -> bool {
        match self {
            Self::TerminalOnly => active == BubbleActiveSurface::RawTerminal,
            Self::Workspace => matches!(
                active,
                BubbleActiveSurface::RawTerminal | BubbleActiveSurface::VisualAgent
            ),
            Self::CodeOrDiffPreview => active == BubbleActiveSurface::CodeOrDiffPreview,
            Self::MobileWorkspace => active == BubbleActiveSurface::MobileWorkspace,
            Self::MobileTerminal => active == BubbleActiveSurface::MobileTerminal,
        }
    }
}

/// Declarative timing schedule required by every registered floating bubble.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BubbleTimingSchedule {
    /// Minimum whole days elapsed since first install before eligible (0 = Day 0).
    pub min_days_since_install: u32,
    /// Default grace delay after trigger condition holds before showing (ms).
    pub trigger_delay_ms: u64,
    /// Optional shorter delay when a high-intent contextual event just fired (ms).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contextual_trigger_delay_ms: Option<u64>,
    /// Auto-dismiss timeout while pointer is not hovering (`None` = stay until dismissed).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_dismiss_ms: Option<u64>,
    /// Grace time after pointer leaves hover before auto-dismiss completes (ms).
    pub hover_resume_grace_ms: u64,
    /// Cooldown after temporary Dismiss before this same bubble can re-trigger
    /// (`None` = cooled down for the remainder of the current app session).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dismiss_cooldown_ms: Option<u64>,
    /// Optional auto-retire threshold after N ignored auto-dismissals (`None` = never).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_auto_dismissals_before_silent: Option<u32>,
}

/// Static descriptor for every registered floating bubble.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BubbleDescriptor {
    pub id: String,
    pub bubble_type: BubbleType,
    pub priority: BubblePriority,
    pub surface_scope: BubbleSurfaceScope,
    pub platforms: Vec<BubblePlatform>,
    pub schedule: BubbleTimingSchedule,
    /// Tie-break order within the same priority tier (smaller wins).
    pub order: u32,
    /// True for keystroke-driven synchronous P0 bubbles (`bot_mention`,
    /// `resume_quick_recall`) that are checked via `can_show_immediate_p0`
    /// rather than background workspace evaluation.
    #[serde(default)]
    pub immediate_trigger_only: bool,
}

/// Builds the canonical cross-platform descriptor catalog filtered for `platform`.
pub fn default_catalog_for(platform: BubblePlatform) -> Vec<BubbleDescriptor> {
    let desktop = vec![
        BubblePlatform::Macos,
        BubblePlatform::Windows,
        BubblePlatform::Linux,
    ];
    let all_clients = vec![
        BubblePlatform::Macos,
        BubblePlatform::Windows,
        BubblePlatform::Linux,
        BubblePlatform::Ios,
        BubblePlatform::Web,
    ];

    let all = vec![
        // ---- P0: Critical Notification Bubbles (Guaranteed on Trigger) ----
        BubbleDescriptor {
            id: BUBBLE_BOT_MENTION.to_string(),
            bubble_type: BubbleType::Guidance,
            priority: BubblePriority::P0,
            surface_scope: BubbleSurfaceScope::TerminalOnly,
            platforms: desktop.clone(),
            schedule: BubbleTimingSchedule {
                min_days_since_install: 0,
                trigger_delay_ms: 0,
                contextual_trigger_delay_ms: None,
                auto_dismiss_ms: Some(7_000),
                hover_resume_grace_ms: 3_000,
                dismiss_cooldown_ms: Some(30_000),
                max_auto_dismissals_before_silent: None,
            },
            order: 10,
            immediate_trigger_only: true,
        },
        BubbleDescriptor {
            id: BUBBLE_RESUME_QUICK_RECALL.to_string(),
            bubble_type: BubbleType::Guidance,
            priority: BubblePriority::P0,
            surface_scope: BubbleSurfaceScope::TerminalOnly,
            platforms: desktop.clone(),
            schedule: BubbleTimingSchedule {
                min_days_since_install: 0,
                trigger_delay_ms: 0,
                contextual_trigger_delay_ms: None,
                auto_dismiss_ms: Some(8_000),
                hover_resume_grace_ms: 3_000,
                dismiss_cooldown_ms: None,
                max_auto_dismissals_before_silent: None,
            },
            order: 20,
            immediate_trigger_only: true,
        },
        BubbleDescriptor {
            id: BUBBLE_AGENT_HOOKS.to_string(),
            bubble_type: BubbleType::Guidance,
            priority: BubblePriority::P0,
            surface_scope: BubbleSurfaceScope::Workspace,
            platforms: desktop.clone(),
            schedule: BubbleTimingSchedule {
                min_days_since_install: 0,
                trigger_delay_ms: 2_500,
                contextual_trigger_delay_ms: Some(1_500),
                auto_dismiss_ms: Some(18_000),
                hover_resume_grace_ms: 5_000,
                dismiss_cooldown_ms: None,
                max_auto_dismissals_before_silent: None,
            },
            order: 30,
            immediate_trigger_only: false,
        },
        BubbleDescriptor {
            id: BUBBLE_REMOTE_SSH_INJECT.to_string(),
            bubble_type: BubbleType::Guidance,
            priority: BubblePriority::P0,
            surface_scope: BubbleSurfaceScope::TerminalOnly,
            platforms: desktop.clone(),
            schedule: BubbleTimingSchedule {
                min_days_since_install: 0,
                trigger_delay_ms: 2_000,
                contextual_trigger_delay_ms: None,
                auto_dismiss_ms: Some(18_000),
                hover_resume_grace_ms: 5_000,
                dismiss_cooldown_ms: None,
                max_auto_dismissals_before_silent: None,
            },
            order: 40,
            immediate_trigger_only: false,
        },
        // ---- P1: Standard Feature Discovery (Install-Age Gated + Max 1 / Session) ----
        BubbleDescriptor {
            id: BUBBLE_INLINE_REVIEW_ANNOTATION.to_string(),
            bubble_type: BubbleType::Guidance,
            priority: BubblePriority::P1,
            surface_scope: BubbleSurfaceScope::CodeOrDiffPreview,
            platforms: desktop.clone(),
            schedule: BubbleTimingSchedule {
                min_days_since_install: 0,
                trigger_delay_ms: 1_200,
                contextual_trigger_delay_ms: None,
                auto_dismiss_ms: Some(15_000),
                hover_resume_grace_ms: 5_000,
                dismiss_cooldown_ms: None,
                max_auto_dismissals_before_silent: Some(3),
            },
            order: 100,
            immediate_trigger_only: false,
        },
        BubbleDescriptor {
            id: BUBBLE_VISUAL_AGENT.to_string(),
            bubble_type: BubbleType::Guidance,
            priority: BubblePriority::P1,
            surface_scope: BubbleSurfaceScope::TerminalOnly,
            platforms: desktop.clone(),
            schedule: BubbleTimingSchedule {
                min_days_since_install: 0,
                trigger_delay_ms: 3_000,
                contextual_trigger_delay_ms: Some(1_500),
                auto_dismiss_ms: Some(14_000),
                hover_resume_grace_ms: 5_000,
                dismiss_cooldown_ms: None,
                max_auto_dismissals_before_silent: Some(3),
            },
            order: 110,
            immediate_trigger_only: false,
        },
        BubbleDescriptor {
            id: BUBBLE_QUICK_PALETTE_SEARCH.to_string(),
            bubble_type: BubbleType::Guidance,
            priority: BubblePriority::P1,
            surface_scope: BubbleSurfaceScope::Workspace,
            platforms: desktop.clone(),
            schedule: BubbleTimingSchedule {
                min_days_since_install: 1,
                trigger_delay_ms: 4_000,
                contextual_trigger_delay_ms: None,
                auto_dismiss_ms: Some(14_000),
                hover_resume_grace_ms: 5_000,
                dismiss_cooldown_ms: None,
                max_auto_dismissals_before_silent: Some(3),
            },
            order: 120,
            immediate_trigger_only: false,
        },
        BubbleDescriptor {
            id: BUBBLE_TERMINAL_TABLE_COPY.to_string(),
            bubble_type: BubbleType::Guidance,
            priority: BubblePriority::P1,
            surface_scope: BubbleSurfaceScope::TerminalOnly,
            platforms: desktop.clone(),
            schedule: BubbleTimingSchedule {
                min_days_since_install: 1,
                trigger_delay_ms: 400,
                contextual_trigger_delay_ms: None,
                auto_dismiss_ms: Some(12_000),
                hover_resume_grace_ms: 5_000,
                dismiss_cooldown_ms: None,
                max_auto_dismissals_before_silent: Some(3),
            },
            order: 130,
            immediate_trigger_only: false,
        },
        BubbleDescriptor {
            id: BUBBLE_COMMAND_PALETTE_SEARCH.to_string(),
            bubble_type: BubbleType::Guidance,
            priority: BubblePriority::P1,
            surface_scope: BubbleSurfaceScope::Workspace,
            platforms: desktop,
            schedule: BubbleTimingSchedule {
                min_days_since_install: 2,
                trigger_delay_ms: 4_000,
                contextual_trigger_delay_ms: None,
                auto_dismiss_ms: Some(14_000),
                hover_resume_grace_ms: 5_000,
                dismiss_cooldown_ms: None,
                max_auto_dismissals_before_silent: Some(3),
            },
            order: 140,
            immediate_trigger_only: false,
        },
        BubbleDescriptor {
            id: BUBBLE_ACCOUNT_SIGN_IN.to_string(),
            bubble_type: BubbleType::Guidance,
            priority: BubblePriority::P1,
            surface_scope: BubbleSurfaceScope::Workspace,
            platforms: all_clients,
            schedule: BubbleTimingSchedule {
                min_days_since_install: 3,
                trigger_delay_ms: 5_000,
                contextual_trigger_delay_ms: None,
                auto_dismiss_ms: Some(16_000),
                hover_resume_grace_ms: 5_000,
                dismiss_cooldown_ms: None,
                max_auto_dismissals_before_silent: Some(3),
            },
            order: 150,
            immediate_trigger_only: false,
        },
    ];

    all.into_iter()
        .filter(|d| d.platforms.contains(&platform))
        .collect()
}

// ---------------------------------------------------------------------------
// Persistent & Runtime Context Snapshots (JSON-Serializable Contract)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BubblePersistentState {
    #[serde(default = "default_schema_version")]
    pub schema_version: u32,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_install_epoch_ms: Option<i64>,
    #[serde(default)]
    pub never_show_ids: BTreeSet<String>,
    #[serde(default)]
    pub graduated_ids: BTreeSet<String>,
    #[serde(default)]
    pub auto_dismiss_counts: BTreeMap<String, u32>,
}

fn default_schema_version() -> u32 {
    FLOATING_BUBBLE_STATE_SCHEMA_VERSION
}

fn default_true() -> bool {
    true
}

impl Default for BubblePersistentState {
    fn default() -> Self {
        Self {
            schema_version: FLOATING_BUBBLE_STATE_SCHEMA_VERSION,
            enabled: true,
            first_install_epoch_ms: None,
            never_show_ids: BTreeSet::new(),
            graduated_ids: BTreeSet::new(),
            auto_dismiss_counts: BTreeMap::new(),
        }
    }
}

/// Snapshot of the host client's current UI and domain state passed to
/// `BubbleEngine::evaluate`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BubbleContext {
    pub active_surface: BubbleActiveSurface,
    #[serde(default = "default_true")]
    pub is_active_window: bool,
    #[serde(default)]
    pub is_blocking_overlay_active: bool,
    #[serde(default)]
    pub agent_hooks_enabled: bool,
    #[serde(default)]
    pub hooks_onboarding_completed: bool,
    #[serde(default)]
    pub installed_agent_cli_count: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_foreground_agent_id: Option<String>,
    #[serde(default)]
    pub has_any_remote_hooks_installed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote_ssh_host_needing_hooks: Option<String>,
    #[serde(default)]
    pub preview_supports_review_annotations: bool,
    #[serde(default)]
    pub has_existing_review_annotations: bool,
    #[serde(default)]
    pub is_cloud_available: bool,
    #[serde(default)]
    pub is_account_signed_in: bool,
    #[serde(default)]
    pub has_multiple_tabs_or_splits: bool,
    #[serde(default)]
    pub has_terminal_interaction: bool,
    #[serde(default)]
    pub table_selection_detected: bool,
    /// Client-supplied IDs known from legacy preferences or historical state
    /// to have already been triggered/used before.
    #[serde(default)]
    pub pre_graduated_ids: Vec<String>,
    /// Optional debug/QA override for simulated elapsed days since first install.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub simulated_install_days_override: Option<u32>,
    /// When true (e.g. Help -> Replay Onboarding Tips), skip grace delay and
    /// present the top eligible bubble immediately.
    #[serde(default)]
    pub force_immediate: bool,
    /// Optional client-defined boolean trigger flags for custom descriptors.
    #[serde(default)]
    pub custom_trigger_flags: BTreeMap<String, bool>,
}

impl Default for BubbleContext {
    fn default() -> Self {
        Self {
            active_surface: BubbleActiveSurface::RawTerminal,
            is_active_window: true,
            is_blocking_overlay_active: false,
            agent_hooks_enabled: false,
            hooks_onboarding_completed: false,
            installed_agent_cli_count: 0,
            active_foreground_agent_id: None,
            has_any_remote_hooks_installed: false,
            remote_ssh_host_needing_hooks: None,
            preview_supports_review_annotations: false,
            has_existing_review_annotations: false,
            is_cloud_available: false,
            is_account_signed_in: false,
            has_multiple_tabs_or_splits: false,
            has_terminal_interaction: false,
            table_selection_detected: false,
            pre_graduated_ids: Vec::new(),
            simulated_install_days_override: None,
            force_immediate: false,
            custom_trigger_flags: BTreeMap::new(),
        }
    }
}

/// Output decision emitted by `BubbleEngine::evaluate`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum BubbleDecision {
    /// No bubble should be shown or scheduled right now.
    None,
    /// Temporarily hide any currently visible bubble because a blocking overlay
    /// or inactive window took over (does not consume cooldown or retirement).
    Suspend,
    /// Keep displaying the currently visible bubble unchanged.
    KeepCurrent { bubble_id: String },
    /// Schedule `bubble_id` to appear after `delay_ms`.
    Schedule {
        bubble_id: String,
        priority: BubblePriority,
        surface_scope: BubbleSurfaceScope,
        delay_ms: u64,
        preempt_current: bool,
        auto_dismiss_ms: Option<u64>,
        hover_resume_grace_ms: u64,
    },
    /// Show `bubble_id` immediately (delay == 0 or replay override).
    ShowNow {
        bubble_id: String,
        priority: BubblePriority,
        surface_scope: BubbleSurfaceScope,
        preempted_previous: bool,
        auto_dismiss_ms: Option<u64>,
        hover_resume_grace_ms: u64,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BubbleEvalOutcome {
    pub decision: BubbleDecision,
    pub state_changed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub persistent_state_json: Option<String>,
}

/// User or host action applied to `BubbleEngine::apply_action`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum BubbleAction {
    Shown {
        bubble_id: String,
    },
    EntryTriggered {
        bubble_id: String,
        #[serde(default = "default_true")]
        graduate: bool,
    },
    Dismissed {
        bubble_id: String,
    },
    NeverShowAgain {
        bubble_id: String,
    },
    AutoDismissed {
        bubble_id: String,
    },
    FeatureGraduated {
        bubble_id: String,
    },
    SetEnabled {
        enabled: bool,
    },
    ResetAll {
        #[serde(default = "default_true")]
        preserve_install_date: bool,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BubbleActionOutcome {
    pub state_changed: bool,
    pub should_hide_active: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub persistent_state_json: Option<String>,
}

// ---------------------------------------------------------------------------
// Cross-Platform Bubble Engine
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct BubbleEngine {
    platform: BubblePlatform,
    catalog: Vec<BubbleDescriptor>,
    persistent: BubblePersistentState,
    /// True once ANY P1 bubble has been shown during this app launch session.
    p1_shown_in_session: bool,
    /// Monotonic `now_ms` timestamp of the last temporary dismiss / auto-dismiss
    /// per bubble ID within this app launch session.
    dismissed_at_ms: HashMap<String, u64>,
    /// Currently visible bubble ID tracked by the scheduler.
    active_bubble_id: Option<String>,
    /// Whether the currently visible bubble is temporarily suspended by an overlay.
    active_suspended: bool,
}

impl BubbleEngine {
    /// Creates a new engine for `platform`, restoring `persistent_state_json`
    /// when valid (gracefully falling back to defaults on corrupt/missing JSON)
    /// and stamping `first_install_epoch_ms` if not yet recorded.
    pub fn new(
        platform: BubblePlatform,
        persistent_state_json: Option<&str>,
        wall_clock_epoch_ms: i64,
    ) -> Self {
        let mut persistent = persistent_state_json
            .and_then(|raw| serde_json::from_str::<BubblePersistentState>(raw).ok())
            .unwrap_or_default();
        if persistent.schema_version == 0 {
            persistent.schema_version = FLOATING_BUBBLE_STATE_SCHEMA_VERSION;
        }
        if persistent.first_install_epoch_ms.is_none() && wall_clock_epoch_ms > 0 {
            persistent.first_install_epoch_ms = Some(wall_clock_epoch_ms);
        }
        Self {
            platform,
            catalog: default_catalog_for(platform),
            persistent,
            p1_shown_in_session: false,
            dismissed_at_ms: HashMap::new(),
            active_bubble_id: None,
            active_suspended: false,
        }
    }

    pub fn platform(&self) -> BubblePlatform {
        self.platform
    }

    pub fn catalog(&self) -> &[BubbleDescriptor] {
        &self.catalog
    }

    /// Registers or replaces a custom descriptor for clients that want
    /// platform-specific extensions while sharing the exact same engine rules.
    pub fn register_descriptor(&mut self, descriptor: BubbleDescriptor) {
        if !descriptor.platforms.contains(&self.platform) {
            return;
        }
        if let Some(existing) = self.catalog.iter_mut().find(|d| d.id == descriptor.id) {
            *existing = descriptor;
        } else {
            self.catalog.push(descriptor);
        }
    }

    pub fn persistent_state(&self) -> &BubblePersistentState {
        &self.persistent
    }

    pub fn export_state_json(&self) -> String {
        serde_json::to_string(&self.persistent).unwrap_or_else(|_| "{}".to_string())
    }

    pub fn is_enabled(&self) -> bool {
        self.persistent.enabled
    }

    pub fn has_shown_p1_in_session(&self) -> bool {
        self.p1_shown_in_session
    }

    pub fn active_bubble_id(&self) -> Option<&str> {
        self.active_bubble_id.as_deref()
    }

    pub fn descriptor(&self, bubble_id: &str) -> Option<&BubbleDescriptor> {
        self.catalog.iter().find(|d| d.id == bubble_id)
    }

    pub fn days_since_install(
        &self,
        wall_clock_epoch_ms: i64,
        simulated_override: Option<u32>,
    ) -> u32 {
        if let Some(days) = simulated_override {
            return days;
        }
        let Some(installed_ms) = self.persistent.first_install_epoch_ms else {
            return 0;
        };
        if wall_clock_epoch_ms <= installed_ms {
            return 0;
        }
        let elapsed = wall_clock_epoch_ms.saturating_sub(installed_ms);
        u32::try_from(elapsed / MILLIS_PER_DAY).unwrap_or(u32::MAX)
    }

    /// Synchronous eligibility check for instant keystroke-driven P0 bubbles
    /// (such as `@` Bot mention and `^P` resume quick recall).
    pub fn can_show_immediate_p0(
        &self,
        bubble_id: &str,
        active_surface: BubbleActiveSurface,
        now_ms: u64,
    ) -> bool {
        if !self.persistent.enabled {
            return false;
        }
        let Some(desc) = self.descriptor(bubble_id) else {
            return false;
        };
        if desc.priority != BubblePriority::P0 {
            return false;
        }
        if !desc.surface_scope.matches(active_surface) {
            return false;
        }
        !self.is_permanently_retired(desc) && !self.is_in_dismiss_cooldown(desc, now_ms)
    }

    /// Evaluates the current host context and decides whether to show, schedule,
    /// preempt, keep, suspend, or hide a floating bubble.
    pub fn evaluate(
        &mut self,
        ctx: &BubbleContext,
        now_ms: u64,
        wall_clock_epoch_ms: i64,
    ) -> BubbleEvalOutcome {
        let mut state_changed = false;

        if self.persistent.first_install_epoch_ms.is_none() && wall_clock_epoch_ms > 0 {
            self.persistent.first_install_epoch_ms = Some(wall_clock_epoch_ms);
            state_changed = true;
        }

        // Step 1: Always absorb pre-existing / already-satisfied graduation
        // signals first so previously triggered conditions permanently retire
        // their bubbles even if the bubble was never displayed yet.
        if self.absorb_retroactive_graduations(ctx) {
            state_changed = true;
        }

        // Clear active bubble if it just became permanently retired.
        if let Some(active_id) = self.active_bubble_id.clone()
            && self
                .descriptor(&active_id)
                .is_none_or(|d| self.is_permanently_retired(d))
        {
            self.active_bubble_id = None;
            self.active_suspended = false;
        }

        if !self.persistent.enabled {
            self.active_bubble_id = None;
            self.active_suspended = false;
            return self.make_eval_outcome(BubbleDecision::None, state_changed);
        }

        if !ctx.is_active_window || ctx.is_blocking_overlay_active {
            if self.active_bubble_id.is_some() {
                self.active_suspended = true;
                return self.make_eval_outcome(BubbleDecision::Suspend, state_changed);
            }
            return self.make_eval_outcome(BubbleDecision::None, state_changed);
        }

        // If the previously active bubble is no longer valid on the current
        // surface or its trigger no longer holds, retire it from active slot.
        if let Some(active_id) = self.active_bubble_id.clone() {
            let keep_active = self.descriptor(&active_id).is_some_and(|desc| {
                !desc.immediate_trigger_only
                    && desc.surface_scope.matches(ctx.active_surface)
                    && self.is_trigger_satisfied(desc, ctx)
                    && !self.is_permanently_retired(desc)
                    && !self.is_in_dismiss_cooldown(desc, now_ms)
            });
            if !keep_active {
                self.active_bubble_id = None;
                self.active_suspended = false;
            }
        }

        let elapsed_days =
            self.days_since_install(wall_clock_epoch_ms, ctx.simulated_install_days_override);
        let best = self.select_best_candidate(ctx, elapsed_days, now_ms);

        let Some(candidate) = best else {
            self.active_bubble_id = None;
            self.active_suspended = false;
            return self.make_eval_outcome(BubbleDecision::None, state_changed);
        };

        // If the winning candidate is already the active bubble:
        if self.active_bubble_id.as_deref() == Some(candidate.id.as_str()) {
            if self.active_suspended {
                self.active_suspended = false;
                return self.make_eval_outcome(
                    BubbleDecision::ShowNow {
                        bubble_id: candidate.id.clone(),
                        priority: candidate.priority,
                        surface_scope: candidate.surface_scope,
                        preempted_previous: false,
                        auto_dismiss_ms: candidate.schedule.auto_dismiss_ms,
                        hover_resume_grace_ms: candidate.schedule.hover_resume_grace_ms,
                    },
                    state_changed,
                );
            }
            return self.make_eval_outcome(
                BubbleDecision::KeepCurrent {
                    bubble_id: candidate.id.clone(),
                },
                state_changed,
            );
        }

        // Check whether an existing active bubble is being preempted.
        let active_priority = self
            .active_bubble_id
            .as_deref()
            .and_then(|id| self.descriptor(id))
            .map(|d| d.priority);

        if let Some(current_prio) = active_priority
            && candidate.priority >= current_prio
            && let Some(active_id) = self.active_bubble_id.clone()
        {
            if self.active_suspended {
                self.active_suspended = false;
                if let Some(active_desc) = self.descriptor(&active_id).cloned() {
                    return self.make_eval_outcome(
                        BubbleDecision::ShowNow {
                            bubble_id: active_desc.id,
                            priority: active_desc.priority,
                            surface_scope: active_desc.surface_scope,
                            preempted_previous: false,
                            auto_dismiss_ms: active_desc.schedule.auto_dismiss_ms,
                            hover_resume_grace_ms: active_desc.schedule.hover_resume_grace_ms,
                        },
                        state_changed,
                    );
                }
            }
            return self.make_eval_outcome(
                BubbleDecision::KeepCurrent {
                    bubble_id: active_id,
                },
                state_changed,
            );
        }

        let preempting = active_priority.is_some();
        let delay_ms = if ctx.force_immediate {
            0
        } else {
            self.resolved_delay_ms(&candidate, ctx)
        };

        let decision = if delay_ms == 0 {
            BubbleDecision::ShowNow {
                bubble_id: candidate.id,
                priority: candidate.priority,
                surface_scope: candidate.surface_scope,
                preempted_previous: preempting,
                auto_dismiss_ms: candidate.schedule.auto_dismiss_ms,
                hover_resume_grace_ms: candidate.schedule.hover_resume_grace_ms,
            }
        } else {
            BubbleDecision::Schedule {
                bubble_id: candidate.id,
                priority: candidate.priority,
                surface_scope: candidate.surface_scope,
                delay_ms,
                preempt_current: preempting,
                auto_dismiss_ms: candidate.schedule.auto_dismiss_ms,
                hover_resume_grace_ms: candidate.schedule.hover_resume_grace_ms,
            }
        };

        self.make_eval_outcome(decision, state_changed)
    }

    /// Applies a lifecycle or user-interaction transition.
    pub fn apply_action(&mut self, action: BubbleAction, now_ms: u64) -> BubbleActionOutcome {
        let mut state_changed = false;
        let mut should_hide_active = false;

        match action {
            BubbleAction::Shown { bubble_id } => {
                if let Some((priority, immediate_only)) = self
                    .descriptor(&bubble_id)
                    .map(|d| (d.priority, d.immediate_trigger_only))
                {
                    if priority == BubblePriority::P1 {
                        self.p1_shown_in_session = true;
                    }
                    if !immediate_only {
                        self.active_bubble_id = Some(bubble_id);
                        self.active_suspended = false;
                    }
                }
            }
            BubbleAction::EntryTriggered {
                bubble_id,
                graduate,
            } => {
                if self.active_bubble_id.as_deref() == Some(bubble_id.as_str()) {
                    self.active_bubble_id = None;
                    self.active_suspended = false;
                    should_hide_active = true;
                }
                if graduate && self.persistent.graduated_ids.insert(bubble_id) {
                    state_changed = true;
                }
            }
            BubbleAction::Dismissed { bubble_id } => {
                if self.active_bubble_id.as_deref() == Some(bubble_id.as_str()) {
                    self.active_bubble_id = None;
                    self.active_suspended = false;
                    should_hide_active = true;
                }
                self.dismissed_at_ms.insert(bubble_id, now_ms);
            }
            BubbleAction::NeverShowAgain { bubble_id } => {
                if self.active_bubble_id.as_deref() == Some(bubble_id.as_str()) {
                    self.active_bubble_id = None;
                    self.active_suspended = false;
                    should_hide_active = true;
                }
                if self.persistent.never_show_ids.insert(bubble_id) {
                    state_changed = true;
                }
            }
            BubbleAction::AutoDismissed { bubble_id } => {
                if self.active_bubble_id.as_deref() == Some(bubble_id.as_str()) {
                    self.active_bubble_id = None;
                    self.active_suspended = false;
                    should_hide_active = true;
                }
                self.dismissed_at_ms.insert(bubble_id.clone(), now_ms);
                let count = self
                    .persistent
                    .auto_dismiss_counts
                    .entry(bubble_id)
                    .or_insert(0);
                *count = count.saturating_add(1);
                state_changed = true;
            }
            BubbleAction::FeatureGraduated { bubble_id } => {
                if self.active_bubble_id.as_deref() == Some(bubble_id.as_str()) {
                    self.active_bubble_id = None;
                    self.active_suspended = false;
                    should_hide_active = true;
                }
                if self.persistent.graduated_ids.insert(bubble_id) {
                    state_changed = true;
                }
            }
            BubbleAction::SetEnabled { enabled } => {
                if self.persistent.enabled != enabled {
                    self.persistent.enabled = enabled;
                    state_changed = true;
                }
                if !enabled && self.active_bubble_id.is_some() {
                    self.active_bubble_id = None;
                    self.active_suspended = false;
                    should_hide_active = true;
                }
            }
            BubbleAction::ResetAll {
                preserve_install_date,
            } => {
                let saved_install = if preserve_install_date {
                    self.persistent.first_install_epoch_ms
                } else {
                    None
                };
                self.persistent = BubblePersistentState {
                    schema_version: FLOATING_BUBBLE_STATE_SCHEMA_VERSION,
                    enabled: true,
                    first_install_epoch_ms: saved_install,
                    never_show_ids: BTreeSet::new(),
                    graduated_ids: BTreeSet::new(),
                    auto_dismiss_counts: BTreeMap::new(),
                };
                self.p1_shown_in_session = false;
                self.dismissed_at_ms.clear();
                if self.active_bubble_id.is_some() {
                    self.active_bubble_id = None;
                    self.active_suspended = false;
                    should_hide_active = true;
                }
                state_changed = true;
            }
        }

        BubbleActionOutcome {
            state_changed,
            should_hide_active,
            persistent_state_json: if state_changed {
                Some(self.export_state_json())
            } else {
                None
            },
        }
    }

    // -----------------------------------------------------------------------
    // Internal Policy Helpers
    // -----------------------------------------------------------------------

    fn absorb_retroactive_graduations(&mut self, ctx: &BubbleContext) -> bool {
        let mut changed = false;

        if ctx.agent_hooks_enabled || ctx.hooks_onboarding_completed {
            changed |= self
                .persistent
                .graduated_ids
                .insert(BUBBLE_AGENT_HOOKS.to_string());
        }
        if ctx.has_any_remote_hooks_installed {
            changed |= self
                .persistent
                .graduated_ids
                .insert(BUBBLE_REMOTE_SSH_INJECT.to_string());
        }
        if ctx.has_existing_review_annotations {
            changed |= self
                .persistent
                .graduated_ids
                .insert(BUBBLE_INLINE_REVIEW_ANNOTATION.to_string());
        }
        if ctx.active_surface == BubbleActiveSurface::VisualAgent {
            changed |= self
                .persistent
                .graduated_ids
                .insert(BUBBLE_VISUAL_AGENT.to_string());
        }
        if ctx.is_account_signed_in {
            changed |= self
                .persistent
                .graduated_ids
                .insert(BUBBLE_ACCOUNT_SIGN_IN.to_string());
        }
        for id in &ctx.pre_graduated_ids {
            if !id.is_empty() {
                changed |= self.persistent.graduated_ids.insert(id.clone());
            }
        }

        changed
    }

    fn is_permanently_retired(&self, desc: &BubbleDescriptor) -> bool {
        if self.persistent.never_show_ids.contains(&desc.id)
            || self.persistent.graduated_ids.contains(&desc.id)
        {
            return true;
        }
        if let Some(max_auto) = desc.schedule.max_auto_dismissals_before_silent {
            let count = self
                .persistent
                .auto_dismiss_counts
                .get(&desc.id)
                .copied()
                .unwrap_or(0);
            if count >= max_auto {
                return true;
            }
        }
        false
    }

    fn is_in_dismiss_cooldown(&self, desc: &BubbleDescriptor, now_ms: u64) -> bool {
        let Some(&dismissed_at) = self.dismissed_at_ms.get(&desc.id) else {
            return false;
        };
        match desc.schedule.dismiss_cooldown_ms {
            None => true,
            Some(cooldown_ms) => now_ms.saturating_sub(dismissed_at) < cooldown_ms,
        }
    }

    fn select_best_candidate(
        &self,
        ctx: &BubbleContext,
        elapsed_days: u32,
        now_ms: u64,
    ) -> Option<BubbleDescriptor> {
        let mut eligible: Vec<&BubbleDescriptor> = self
            .catalog
            .iter()
            .filter(|desc| {
                if desc.immediate_trigger_only {
                    return false;
                }
                if !desc.surface_scope.matches(ctx.active_surface) {
                    return false;
                }
                if self.is_permanently_retired(desc) || self.is_in_dismiss_cooldown(desc, now_ms) {
                    return false;
                }
                if desc.priority == BubblePriority::P1 {
                    if elapsed_days < desc.schedule.min_days_since_install {
                        return false;
                    }
                    let is_already_active =
                        self.active_bubble_id.as_deref() == Some(desc.id.as_str());
                    if self.p1_shown_in_session && !is_already_active {
                        return false;
                    }
                }
                self.is_trigger_satisfied(desc, ctx)
            })
            .collect();

        eligible.sort_by_key(|d| (d.priority, d.order));
        eligible.first().map(|d| (*d).clone())
    }

    fn is_trigger_satisfied(&self, desc: &BubbleDescriptor, ctx: &BubbleContext) -> bool {
        match desc.id.as_str() {
            BUBBLE_AGENT_HOOKS => {
                !ctx.agent_hooks_enabled
                    && !ctx.hooks_onboarding_completed
                    && (ctx.installed_agent_cli_count > 0
                        || ctx.active_foreground_agent_id.is_some())
            }
            BUBBLE_REMOTE_SSH_INJECT => ctx
                .remote_ssh_host_needing_hooks
                .as_deref()
                .is_some_and(|h| !h.trim().is_empty()),
            BUBBLE_INLINE_REVIEW_ANNOTATION => {
                ctx.preview_supports_review_annotations && !ctx.has_existing_review_annotations
            }
            BUBBLE_VISUAL_AGENT => {
                let hooks_handled = ctx.agent_hooks_enabled
                    || ctx.hooks_onboarding_completed
                    || self.persistent.never_show_ids.contains(BUBBLE_AGENT_HOOKS)
                    || self.persistent.graduated_ids.contains(BUBBLE_AGENT_HOOKS)
                    || self.dismissed_at_ms.contains_key(BUBBLE_AGENT_HOOKS);
                hooks_handled && ctx.active_foreground_agent_id.is_some()
            }
            BUBBLE_QUICK_PALETTE_SEARCH => true,
            BUBBLE_TERMINAL_TABLE_COPY => ctx.table_selection_detected,
            BUBBLE_COMMAND_PALETTE_SEARCH => {
                ctx.has_multiple_tabs_or_splits || ctx.has_terminal_interaction
            }
            BUBBLE_ACCOUNT_SIGN_IN => ctx.is_cloud_available && !ctx.is_account_signed_in,
            other => ctx
                .custom_trigger_flags
                .get(other)
                .copied()
                .unwrap_or(false),
        }
    }

    fn resolved_delay_ms(&self, desc: &BubbleDescriptor, ctx: &BubbleContext) -> u64 {
        if let Some(contextual) = desc.schedule.contextual_trigger_delay_ms {
            let has_high_intent = match desc.id.as_str() {
                BUBBLE_AGENT_HOOKS | BUBBLE_VISUAL_AGENT => {
                    ctx.active_foreground_agent_id.is_some()
                }
                _ => false,
            };
            if has_high_intent {
                return contextual;
            }
        }
        desc.schedule.trigger_delay_ms
    }

    fn make_eval_outcome(
        &self,
        decision: BubbleDecision,
        state_changed: bool,
    ) -> BubbleEvalOutcome {
        BubbleEvalOutcome {
            decision,
            state_changed,
            persistent_state_json: if state_changed {
                Some(self.export_state_json())
            } else {
                None
            },
        }
    }
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    const DAY0_EPOCH_MS: i64 = 1_700_000_000_000;

    #[test]
    fn default_catalog_for_macos_has_valid_schedules_and_priorities() {
        let catalog = default_catalog_for(BubblePlatform::Macos);
        assert_eq!(catalog.len(), 10);

        let p0_ids: Vec<&str> = catalog
            .iter()
            .filter(|d| d.priority == BubblePriority::P0)
            .map(|d| d.id.as_str())
            .collect();
        assert_eq!(
            p0_ids,
            vec![
                BUBBLE_BOT_MENTION,
                BUBBLE_RESUME_QUICK_RECALL,
                BUBBLE_AGENT_HOOKS,
                BUBBLE_REMOTE_SSH_INJECT,
            ]
        );

        for desc in &catalog {
            assert_eq!(desc.bubble_type, BubbleType::Guidance);
            assert!(desc.schedule.hover_resume_grace_ms > 0);
            assert!(desc.schedule.auto_dismiss_ms.is_some());
        }
    }

    #[test]
    fn terminal_only_p0_bubbles_never_appear_in_visual_or_bots_ui() {
        let engine = BubbleEngine::new(BubblePlatform::Macos, None, DAY0_EPOCH_MS);

        assert!(engine.can_show_immediate_p0(
            BUBBLE_BOT_MENTION,
            BubbleActiveSurface::RawTerminal,
            1_000
        ));
        assert!(!engine.can_show_immediate_p0(
            BUBBLE_BOT_MENTION,
            BubbleActiveSurface::VisualAgent,
            1_000
        ));
        assert!(!engine.can_show_immediate_p0(
            BUBBLE_BOT_MENTION,
            BubbleActiveSurface::BotsWorkspace,
            1_000
        ));
        assert!(!engine.can_show_immediate_p0(
            BUBBLE_BOT_MENTION,
            BubbleActiveSurface::CodeOrDiffPreview,
            1_000
        ));

        assert!(engine.can_show_immediate_p0(
            BUBBLE_RESUME_QUICK_RECALL,
            BubbleActiveSurface::RawTerminal,
            1_000
        ));
        assert!(!engine.can_show_immediate_p0(
            BUBBLE_RESUME_QUICK_RECALL,
            BubbleActiveSurface::VisualAgent,
            1_000
        ));
    }

    #[test]
    fn resume_quick_recall_permanently_retires_once_used_and_survives_restart() {
        let mut engine = BubbleEngine::new(BubblePlatform::Macos, None, DAY0_EPOCH_MS);
        assert!(engine.can_show_immediate_p0(
            BUBBLE_RESUME_QUICK_RECALL,
            BubbleActiveSurface::RawTerminal,
            1_000
        ));

        // User presses Enter / second ^P / ^N -> permanent graduation.
        let outcome = engine.apply_action(
            BubbleAction::FeatureGraduated {
                bubble_id: BUBBLE_RESUME_QUICK_RECALL.to_string(),
            },
            2_000,
        );
        assert!(outcome.state_changed);
        let saved = outcome.persistent_state_json.unwrap();

        // Reload in a brand-new app session -> still permanently retired.
        let reloaded = BubbleEngine::new(
            BubblePlatform::Macos,
            Some(&saved),
            DAY0_EPOCH_MS + 10 * MILLIS_PER_DAY,
        );
        assert!(!reloaded.can_show_immediate_p0(
            BUBBLE_RESUME_QUICK_RECALL,
            BubbleActiveSurface::RawTerminal,
            5_000
        ));
    }

    #[test]
    fn pre_emptive_graduation_before_install_day_prevents_future_display() {
        let mut engine = BubbleEngine::new(BubblePlatform::Macos, None, DAY0_EPOCH_MS);

        // On Day 0 (before Day 1 quick_palette_search is even eligible), user uses QuickPalette.
        let outcome = engine.apply_action(
            BubbleAction::FeatureGraduated {
                bubble_id: BUBBLE_QUICK_PALETTE_SEARCH.to_string(),
            },
            1_000,
        );
        let saved = outcome.persistent_state_json.unwrap();

        // On Day 2 in a new session, quick_palette_search must NOT appear.
        let mut day2_engine = BubbleEngine::new(
            BubblePlatform::Macos,
            Some(&saved),
            DAY0_EPOCH_MS + 2 * MILLIS_PER_DAY,
        );
        let ctx = BubbleContext {
            active_surface: BubbleActiveSurface::RawTerminal,
            agent_hooks_enabled: true,
            has_terminal_interaction: false,
            ..Default::default()
        };
        let eval = day2_engine.evaluate(&ctx, 10_000, DAY0_EPOCH_MS + 2 * MILLIS_PER_DAY);
        assert_eq!(eval.decision, BubbleDecision::None);
    }

    #[test]
    fn retroactive_existing_state_graduations_persist_even_if_later_toggled_off() {
        let mut engine = BubbleEngine::new(BubblePlatform::Macos, None, DAY0_EPOCH_MS);

        // Existing user already has Hooks enabled and is signed in.
        let ctx_existing = BubbleContext {
            active_surface: BubbleActiveSurface::RawTerminal,
            agent_hooks_enabled: true,
            is_cloud_available: true,
            is_account_signed_in: true,
            ..Default::default()
        };
        let eval1 = engine.evaluate(&ctx_existing, 1_000, DAY0_EPOCH_MS);
        assert!(eval1.state_changed);
        let saved = eval1.persistent_state_json.unwrap();

        // Later (Day 5), user signs out and disables hooks -> bubbles must NOT treat them as new.
        let mut engine2 = BubbleEngine::new(
            BubblePlatform::Macos,
            Some(&saved),
            DAY0_EPOCH_MS + 5 * MILLIS_PER_DAY,
        );
        let ctx_later = BubbleContext {
            active_surface: BubbleActiveSurface::RawTerminal,
            agent_hooks_enabled: false,
            installed_agent_cli_count: 3,
            is_cloud_available: true,
            is_account_signed_in: false,
            ..Default::default()
        };
        let eval2 = engine2.evaluate(&ctx_later, 2_000, DAY0_EPOCH_MS + 5 * MILLIS_PER_DAY);
        // Should skip graduated agent_hooks & account_sign_in and advance to quick_palette_search.
        match eval2.decision {
            BubbleDecision::Schedule { bubble_id, .. } => {
                assert_eq!(bubble_id, BUBBLE_QUICK_PALETTE_SEARCH);
            }
            other => panic!("unexpected decision: {other:?}"),
        }
    }

    #[test]
    fn p1_respects_install_days_and_caps_to_once_per_app_session() {
        let mut engine = BubbleEngine::new(BubblePlatform::Macos, None, DAY0_EPOCH_MS);
        let base_ctx = BubbleContext {
            active_surface: BubbleActiveSurface::RawTerminal,
            agent_hooks_enabled: true,
            is_cloud_available: true,
            is_account_signed_in: false,
            has_terminal_interaction: true,
            ..Default::default()
        };

        // Day 0: Day 1/2/3 P1s are NOT eligible yet.
        let day0 = engine.evaluate(&base_ctx, 1_000, DAY0_EPOCH_MS);
        assert_eq!(day0.decision, BubbleDecision::None);

        // Day 1: quick_palette_search becomes eligible.
        let day1_ts = DAY0_EPOCH_MS + MILLIS_PER_DAY;
        let day1 = engine.evaluate(&base_ctx, 2_000, day1_ts);
        match day1.decision {
            BubbleDecision::Schedule {
                bubble_id,
                priority,
                ..
            } => {
                assert_eq!(bubble_id, BUBBLE_QUICK_PALETTE_SEARCH);
                assert_eq!(priority, BubblePriority::P1);
            }
            other => panic!("expected Day 1 quick_palette_search, got {other:?}"),
        }

        // Mark shown and dismissed -> P1 session quota (1 per launch) is now consumed!
        engine.apply_action(
            BubbleAction::Shown {
                bubble_id: BUBBLE_QUICK_PALETTE_SEARCH.to_string(),
            },
            6_000,
        );
        engine.apply_action(
            BubbleAction::Dismissed {
                bubble_id: BUBBLE_QUICK_PALETTE_SEARCH.to_string(),
            },
            8_000,
        );
        assert!(engine.has_shown_p1_in_session());

        // Even if clock advances to Day 5 within the SAME app session, NO second P1 may show!
        let day5_same_session = engine.evaluate(&base_ctx, 20_000, DAY0_EPOCH_MS + 5 * MILLIS_PER_DAY);
        assert_eq!(day5_same_session.decision, BubbleDecision::None);

        // Starting a NEW app session restores P1 quota for that launch (at most 1 again).
        let saved = engine.export_state_json();
        let mut next_session = BubbleEngine::new(
            BubblePlatform::Macos,
            Some(&saved),
            DAY0_EPOCH_MS + 5 * MILLIS_PER_DAY,
        );
        let next_eval = next_session.evaluate(&base_ctx, 1_000, DAY0_EPOCH_MS + 5 * MILLIS_PER_DAY);
        match next_eval.decision {
            BubbleDecision::Schedule { bubble_id, .. } => {
                assert_eq!(bubble_id, BUBBLE_QUICK_PALETTE_SEARCH);
            }
            other => panic!("expected next session P1, got {other:?}"),
        }
    }

    #[test]
    fn p0_always_fires_and_preempts_visible_p1_even_after_p1_quota_consumed() {
        let mut engine = BubbleEngine::new(BubblePlatform::Macos, None, DAY0_EPOCH_MS);
        let day3 = DAY0_EPOCH_MS + 3 * MILLIS_PER_DAY;
        let p1_ctx = BubbleContext {
            active_surface: BubbleActiveSurface::RawTerminal,
            agent_hooks_enabled: true,
            ..Default::default()
        };

        // Show Day 1 P1.
        let eval1 = engine.evaluate(&p1_ctx, 1_000, day3);
        assert!(matches!(
            eval1.decision,
            BubbleDecision::Schedule { ref bubble_id, .. } if bubble_id == BUBBLE_QUICK_PALETTE_SEARCH
        ));
        engine.apply_action(
            BubbleAction::Shown {
                bubble_id: BUBBLE_QUICK_PALETTE_SEARCH.to_string(),
            },
            5_000,
        );
        assert!(engine.has_shown_p1_in_session());

        // Now user connects via SSH to a remote host without hooks -> P0 remote_ssh_inject MUST preempt P1!
        let ssh_ctx = BubbleContext {
            remote_ssh_host_needing_hooks: Some("dev-box".to_string()),
            ..p1_ctx
        };
        let eval2 = engine.evaluate(&ssh_ctx, 6_000, day3);
        match eval2.decision {
            BubbleDecision::Schedule {
                bubble_id,
                priority,
                preempt_current,
                ..
            } => {
                assert_eq!(bubble_id, BUBBLE_REMOTE_SSH_INJECT);
                assert_eq!(priority, BubblePriority::P0);
                assert!(preempt_current);
            }
            other => panic!("expected P0 preemption, got {other:?}"),
        }
    }

    #[test]
    fn secondary_page_inline_annotation_triggers_only_in_preview_scope() {
        let mut engine = BubbleEngine::new(BubblePlatform::Macos, None, DAY0_EPOCH_MS);

        // In RawTerminal, inline_review_annotation MUST NOT trigger.
        let terminal_ctx = BubbleContext {
            active_surface: BubbleActiveSurface::RawTerminal,
            agent_hooks_enabled: true,
            preview_supports_review_annotations: true,
            ..Default::default()
        };
        assert_eq!(
            engine.evaluate(&terminal_ctx, 1_000, DAY0_EPOCH_MS).decision,
            BubbleDecision::None
        );

        // After opening Code / Diff preview secondary page -> triggers on-demand!
        let preview_ctx = BubbleContext {
            active_surface: BubbleActiveSurface::CodeOrDiffPreview,
            agent_hooks_enabled: true,
            preview_supports_review_annotations: true,
            ..Default::default()
        };
        match engine.evaluate(&preview_ctx, 2_000, DAY0_EPOCH_MS).decision {
            BubbleDecision::Schedule {
                bubble_id,
                surface_scope,
                delay_ms,
                ..
            } => {
                assert_eq!(bubble_id, BUBBLE_INLINE_REVIEW_ANNOTATION);
                assert_eq!(surface_scope, BubbleSurfaceScope::CodeOrDiffPreview);
                assert_eq!(delay_ms, 1_200);
            }
            other => panic!("expected inline_review_annotation, got {other:?}"),
        }
    }

    #[test]
    fn three_action_interactions_dismiss_vs_never_show_vs_entry_trigger() {
        let mut engine = BubbleEngine::new(BubblePlatform::Macos, None, DAY0_EPOCH_MS);

        // 1. Temporary Dismiss on bot_mention enforces 30s cooldown, then allows re-trigger.
        engine.apply_action(
            BubbleAction::Dismissed {
                bubble_id: BUBBLE_BOT_MENTION.to_string(),
            },
            10_000,
        );
        assert!(!engine.can_show_immediate_p0(
            BUBBLE_BOT_MENTION,
            BubbleActiveSurface::RawTerminal,
            25_000
        ));
        assert!(engine.can_show_immediate_p0(
            BUBBLE_BOT_MENTION,
            BubbleActiveSurface::RawTerminal,
            40_000
        ));

        // 2. NeverShowAgain permanently blocks even after cooldown & new session.
        let outcome = engine.apply_action(
            BubbleAction::NeverShowAgain {
                bubble_id: BUBBLE_BOT_MENTION.to_string(),
            },
            41_000,
        );
        let saved = outcome.persistent_state_json.unwrap();
        let reloaded = BubbleEngine::new(BubblePlatform::Macos, Some(&saved), DAY0_EPOCH_MS);
        assert!(!reloaded.can_show_immediate_p0(
            BUBBLE_BOT_MENTION,
            BubbleActiveSurface::RawTerminal,
            100_000
        ));

        // 3. ResetAll restores eligibility while preserving install date.
        let mut reset_engine = reloaded;
        reset_engine.apply_action(
            BubbleAction::ResetAll {
                preserve_install_date: true,
            },
            101_000,
        );
        assert_eq!(
            reset_engine.persistent_state().first_install_epoch_ms,
            Some(DAY0_EPOCH_MS)
        );
        assert!(reset_engine.can_show_immediate_p0(
            BUBBLE_BOT_MENTION,
            BubbleActiveSurface::RawTerminal,
            102_000
        ));
    }

    #[test]
    fn account_sign_in_skips_in_open_source_build_and_triggers_on_day_3_when_cloud_available() {
        let mut engine = BubbleEngine::new(BubblePlatform::Macos, None, DAY0_EPOCH_MS);
        // Graduate Day 1 & Day 2 P1s so Day 3 account_sign_in is next in line.
        for id in [
            BUBBLE_AGENT_HOOKS,
            BUBBLE_QUICK_PALETTE_SEARCH,
            BUBBLE_COMMAND_PALETTE_SEARCH,
        ] {
            engine.apply_action(
                BubbleAction::FeatureGraduated {
                    bubble_id: id.to_string(),
                },
                100,
            );
        }

        let day3 = DAY0_EPOCH_MS + 3 * MILLIS_PER_DAY;
        let oss_ctx = BubbleContext {
            active_surface: BubbleActiveSurface::RawTerminal,
            is_cloud_available: false,
            is_account_signed_in: false,
            ..Default::default()
        };
        assert_eq!(
            engine.evaluate(&oss_ctx, 1_000, day3).decision,
            BubbleDecision::None
        );

        let cloud_ctx = BubbleContext {
            is_cloud_available: true,
            ..oss_ctx
        };
        match engine.evaluate(&cloud_ctx, 2_000, day3).decision {
            BubbleDecision::Schedule { bubble_id, .. } => {
                assert_eq!(bubble_id, BUBBLE_ACCOUNT_SIGN_IN);
            }
            other => panic!("expected account_sign_in on Day 3, got {other:?}"),
        }
    }

    #[test]
    fn blocking_overlay_suspends_visible_bubble_and_restores_without_losing_state() {
        let mut engine = BubbleEngine::new(BubblePlatform::Macos, None, DAY0_EPOCH_MS);
        let ctx = BubbleContext {
            active_surface: BubbleActiveSurface::RawTerminal,
            installed_agent_cli_count: 2,
            ..Default::default()
        };
        engine.apply_action(
            BubbleAction::Shown {
                bubble_id: BUBBLE_AGENT_HOOKS.to_string(),
            },
            3_000,
        );

        let blocked = BubbleContext {
            is_blocking_overlay_active: true,
            ..ctx.clone()
        };
        assert_eq!(
            engine.evaluate(&blocked, 4_000, DAY0_EPOCH_MS).decision,
            BubbleDecision::Suspend
        );

        // Once overlay closes, restores immediately without re-delaying.
        match engine.evaluate(&ctx, 5_000, DAY0_EPOCH_MS).decision {
            BubbleDecision::ShowNow { bubble_id, .. } => {
                assert_eq!(bubble_id, BUBBLE_AGENT_HOOKS);
            }
            other => panic!("expected immediate resume after suspend, got {other:?}"),
        }
    }
}
