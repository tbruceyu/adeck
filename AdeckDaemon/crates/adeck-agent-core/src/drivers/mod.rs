pub mod acp;
pub mod antigravity;
pub mod claude;
pub mod codex;
pub mod cursor;
pub mod gemini;
pub mod opencode;
pub mod plain_text;
pub mod traecli;

use std::path::Path;
use std::sync::Arc;

use crate::driver::{AgentDriver, StreamDecoder};
use crate::ir::{TokenUsage, TranscriptDocument, UsageTurn};
use crate::manifest::{
    AgentDescriptor, AgentManifest, CoordinatorOutputFormat, DriverProtocol, ManifestError,
};

use self::acp::AcpDriver;
use self::antigravity::AntigravityDriver;
use self::claude::{ClaudeDriver, ClaudeTranscriptParser};
use self::codex::{CodexDriver, CodexTranscriptParser};
use self::cursor::CursorDriver;
use self::gemini::GeminiDriver;
use self::opencode::OpenCodeDriver;
use self::plain_text::PlainTextDriver;
use self::traecli::TraeCliDriver;

/// Unified registry mapping canonical agent IDs and aliases to their `AgentDriver` implementations.
#[derive(Clone)]
pub struct AgentRegistry {
    manifest: Arc<AgentManifest>,
    drivers: Vec<Arc<dyn AgentDriver>>,
}

impl AgentRegistry {
    pub fn load_embedded() -> Result<Self, ManifestError> {
        let manifest = AgentManifest::load_embedded()?;
        let drivers = manifest
            .agents
            .iter()
            .cloned()
            .map(Self::instantiate_driver)
            .collect();
        Ok(Self {
            manifest: Arc::new(manifest),
            drivers,
        })
    }

    fn instantiate_driver(desc: AgentDescriptor) -> Arc<dyn AgentDriver> {
        let protocol = desc
            .cli
            .as_ref()
            .map(|c| c.protocol)
            .unwrap_or(DriverProtocol::PlainText);
        match protocol {
            DriverProtocol::Claude => Arc::new(ClaudeDriver::new(desc)),
            DriverProtocol::Cursor => Arc::new(CursorDriver::new(desc)),
            DriverProtocol::Codex => Arc::new(CodexDriver::new(desc)),
            DriverProtocol::Traecli => Arc::new(TraeCliDriver::new(desc)),
            DriverProtocol::Antigravity => Arc::new(AntigravityDriver::new(desc)),
            DriverProtocol::Gemini => Arc::new(GeminiDriver::new(desc)),
            DriverProtocol::Opencode => Arc::new(OpenCodeDriver::new(desc)),
            DriverProtocol::Acp => Arc::new(AcpDriver::new(desc)),
            DriverProtocol::PlainText => Arc::new(PlainTextDriver::new(desc)),
        }
    }

    pub fn manifest(&self) -> &AgentManifest {
        &self.manifest
    }

    pub fn all_drivers(&self) -> &[Arc<dyn AgentDriver>] {
        &self.drivers
    }

    pub fn adeck_daemon_drivers(&self) -> impl Iterator<Item = &Arc<dyn AgentDriver>> {
        self.drivers
            .iter()
            .filter(|d| d.descriptor().adeck_daemon_enabled)
    }

    pub fn driver(&self, id_or_alias: &str) -> Option<&Arc<dyn AgentDriver>> {
        let needle = id_or_alias.trim().to_ascii_lowercase();
        if needle.is_empty() {
            return None;
        }
        self.drivers
            .iter()
            .find(|d| d.descriptor().matches_id_or_alias(&needle))
    }

    pub fn canonical_id(&self, id_or_alias: &str) -> String {
        let normalized = id_or_alias.trim().to_ascii_lowercase();
        self.driver(&normalized)
            .map(|d| d.id().to_string())
            .unwrap_or(normalized)
    }

    pub fn canonical_desktop_id(&self, id_or_alias: &str) -> String {
        let normalized = id_or_alias.trim().to_ascii_lowercase();
        self.driver(&normalized)
            .map(|d| d.descriptor().canonical_desktop_id().to_string())
            .unwrap_or(normalized)
    }

    /// Creates a stream decoder for a legacy `CoordinatorOutputFormat` (backward-compatibility helper).
    pub fn decoder_for_format(format: CoordinatorOutputFormat) -> Box<dyn StreamDecoder> {
        match format {
            CoordinatorOutputFormat::ClaudeJson => Box::new(claude::ClaudeStreamDecoder::new()),
            CoordinatorOutputFormat::CursorStreamJson => Box::new(cursor::CursorStreamDecoder::new()),
            CoordinatorOutputFormat::CodexJsonl => Box::new(codex::CodexStreamDecoder::new("codex")),
            CoordinatorOutputFormat::AntigravityJson => {
                Box::new(antigravity::AntigravityStreamDecoder::new())
            }
            CoordinatorOutputFormat::GeminiStreamJson => {
                Box::new(gemini::GeminiStreamDecoder::new())
            }
            CoordinatorOutputFormat::OpenCodeJsonl => {
                Box::new(opencode::OpenCodeStreamDecoder::new())
            }
            CoordinatorOutputFormat::AcpJsonRpc => Box::new(acp::AcpStreamDecoder::new()),
            CoordinatorOutputFormat::PlainText => {
                Box::new(plain_text::PlainTextStreamDecoder::new())
            }
        }
    }

    pub fn parse_token_usage(&self, id_or_alias: &str, path: &Path) -> Option<TokenUsage> {
        if let Some(driver) = self.driver(id_or_alias)
            && let Some(parser) = driver.transcript_parser()
        {
            return parser.parse_token_usage(path);
        }
        ClaudeTranscriptParser::parse_claude_like_usage(path)
            .or_else(|| CodexTranscriptParser::parse_codex_usage(path))
    }

    pub fn parse_token_usage_turns(
        &self,
        id_or_alias: &str,
        path: &Path,
        fallback_epoch_secs: f64,
    ) -> Vec<UsageTurn> {
        if let Some(driver) = self.driver(id_or_alias)
            && let Some(parser) = driver.transcript_parser()
        {
            return parser.parse_token_usage_turns(path, fallback_epoch_secs);
        }
        let claude = ClaudeTranscriptParser::parse_claude_like_turns(path, fallback_epoch_secs);
        if !claude.is_empty() {
            return claude;
        }
        CodexTranscriptParser::parse_codex_turns(path, fallback_epoch_secs)
    }

    pub fn parse_transcript(&self, id_or_alias: &str, path: &Path) -> Option<TranscriptDocument> {
        let driver = self.driver(id_or_alias)?;
        let parser = driver.transcript_parser()?;
        parser.parse_transcript(path)
    }
}
