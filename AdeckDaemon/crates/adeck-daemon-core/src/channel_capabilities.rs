//! Canonical capability profile registry for every AdeckDaemon `ChannelKind`.
//!
//! Backed by `AdeckDaemon/assets/channel-capabilities.json` so daemon validation,
//! outbound dispatch, HTTP APIs (`/v1/channels`, `/v1/channels/capabilities`),
//! and desktop/mobile UI pickers share one authoritative contract.

use std::sync::OnceLock;

use serde::{Deserialize, Serialize};

use crate::models::ChannelKind;

const CHANNEL_CAPABILITIES_JSON: &str = include_str!("../../../assets/channel-capabilities.json");

/// Policy describing whether a channel can initiate outbound delivery without
/// a fresh inbound user message.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProactivePushPolicy {
    /// Unattended proactive delivery works reliably at any time (e.g. app token or webhook).
    Always,
    /// Only works within an active/recent user conversation window (e.g. WeChat iLink
    /// short-lived `context_token`); unsuitable for unattended cron or arbitrary proactive pushes.
    SessionWindowOnly,
    /// Channel has no unattended outbound push transport.
    #[default]
    Unsupported,
}

/// Capability profile for a single channel kind.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ChannelCapabilities {
    /// Supports receiving inbound user messages and replying in-session.
    #[serde(default)]
    pub inbound_chat: bool,
    /// Supports rich streaming card updates while a turn is running.
    #[serde(default)]
    pub streaming_cards: bool,
    /// Supports interactive approval/attention resolution within an active chat.
    #[serde(default)]
    pub interactive_approvals: bool,
    /// Supports unattended scheduled/cron result delivery (no recent user turn required).
    #[serde(default)]
    pub cron_delivery: bool,
    /// Supports arbitrary unattended proactive outbound notifications (`bot_send`).
    #[serde(default)]
    pub proactive_push: bool,
    /// Explains whether unattended proactive delivery is always allowed, session-window-only, or unsupported.
    #[serde(default)]
    pub proactive_push_policy: ProactivePushPolicy,
    /// Whether outbound delivery supports an explicit target chat/group/user override.
    #[serde(default)]
    pub supports_target_override: bool,
    /// Whether outbound replies depend on a short-lived inbound `context_token`.
    #[serde(default)]
    pub requires_fresh_context_token: bool,
    /// Optional human-readable explanation when unattended cron/proactive delivery is unsupported.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cron_delivery_unsupported_reason: Option<String>,
}

impl ChannelCapabilities {
    /// Human-readable reason explaining why this channel cannot deliver scheduled/proactive notifications.
    pub fn unsupported_delivery_reason(&self, kind: ChannelKind) -> String {
        if let Some(reason) = self
            .cron_delivery_unsupported_reason
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return reason.to_string();
        }
        format!(
            "channel kind '{}' does not support unattended outbound notifications",
            kind.as_str()
        )
    }
}

/// Full declarative profile entry for a `ChannelKind`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelCapabilityProfile {
    pub kind: ChannelKind,
    pub display_name: String,
    pub summary: String,
    pub capabilities: ChannelCapabilities,
}

#[derive(Debug, Clone, Deserialize)]
struct ChannelCapabilityManifest {
    schema_version: u32,
    channels: Vec<ChannelCapabilityProfile>,
}

static MANIFEST: OnceLock<ChannelCapabilityManifest> = OnceLock::new();

fn manifest() -> &'static ChannelCapabilityManifest {
    MANIFEST.get_or_init(|| {
        let parsed: ChannelCapabilityManifest = serde_json::from_str(CHANNEL_CAPABILITIES_JSON)
            .expect("embedded AdeckDaemon/assets/channel-capabilities.json must be valid JSON");
        assert_eq!(
            parsed.schema_version, 1,
            "unsupported channel-capabilities.json schema_version"
        );
        parsed
    })
}

/// Return all canonical channel capability profiles in manifest order.
pub fn all_channel_capability_profiles() -> &'static [ChannelCapabilityProfile] {
    &manifest().channels
}

/// Return the canonical capability profile for a `ChannelKind`.
pub fn channel_capability_profile(kind: ChannelKind) -> &'static ChannelCapabilityProfile {
    all_channel_capability_profiles()
        .iter()
        .find(|p| p.kind == kind)
        .unwrap_or_else(|| {
            panic!(
                "channel kind '{}' missing from AdeckDaemon/assets/channel-capabilities.json",
                kind.as_str()
            )
        })
}

/// Return the canonical `ChannelCapabilities` for a `ChannelKind`.
pub fn channel_capabilities(kind: ChannelKind) -> &'static ChannelCapabilities {
    &channel_capability_profile(kind).capabilities
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn manifest_covers_every_channel_kind_without_duplicates() {
        let profiles = all_channel_capability_profiles();
        assert_eq!(
            profiles.len(),
            ChannelKind::ALL.len(),
            "every ChannelKind must appear exactly once in channel-capabilities.json"
        );
        for kind in ChannelKind::ALL {
            let count = profiles.iter().filter(|p| p.kind == kind).count();
            assert_eq!(count, 1, "duplicate or missing profile for {:?}", kind);
            let profile = channel_capability_profile(kind);
            assert!(!profile.display_name.trim().is_empty());
            assert!(!profile.summary.trim().is_empty());
        }
    }

    #[test]
    fn wechat_claw_disallows_unattended_cron_and_proactive_push() {
        let caps = ChannelKind::WechatClaw.capabilities();
        assert!(caps.inbound_chat);
        assert!(caps.interactive_approvals);
        assert!(!caps.cron_delivery);
        assert!(!caps.proactive_push);
        assert_eq!(
            caps.proactive_push_policy,
            ProactivePushPolicy::SessionWindowOnly
        );
        assert!(caps.requires_fresh_context_token);
        assert!(!caps.supports_target_override);
        assert!(caps.cron_delivery_unsupported_reason.is_some());
    }

    #[test]
    fn feishu_and_webhook_support_unattended_cron_and_proactive_push() {
        let feishu = ChannelKind::FeishuCli.capabilities();
        assert!(feishu.inbound_chat);
        assert!(feishu.streaming_cards);
        assert!(feishu.interactive_approvals);
        assert!(feishu.cron_delivery);
        assert!(feishu.proactive_push);
        assert_eq!(feishu.proactive_push_policy, ProactivePushPolicy::Always);
        assert!(feishu.supports_target_override);
        assert!(!feishu.requires_fresh_context_token);

        let webhook = ChannelKind::Webhook.capabilities();
        assert!(!webhook.inbound_chat);
        assert!(webhook.cron_delivery);
        assert!(webhook.proactive_push);
        assert_eq!(webhook.proactive_push_policy, ProactivePushPolicy::Always);
        assert!(webhook.supports_target_override);
    }

    #[test]
    fn cron_delivery_channels_must_have_always_proactive_policy() {
        for kind in ChannelKind::ALL {
            let caps = kind.capabilities();
            if caps.cron_delivery {
                assert_eq!(
                    caps.proactive_push_policy,
                    ProactivePushPolicy::Always,
                    "{:?} claims cron_delivery=true without ProactivePushPolicy::Always",
                    kind
                );
                assert!(caps.proactive_push);
            } else {
                assert!(
                    caps.cron_delivery_unsupported_reason
                        .as_deref()
                        .is_some_and(|s| !s.trim().is_empty()),
                    "{:?} must explain why cron_delivery is unsupported",
                    kind
                );
            }
        }
    }
}
