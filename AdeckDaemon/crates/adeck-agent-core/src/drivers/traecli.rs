use std::path::Path;

use crate::driver::{AgentDriver, StreamDecoder, TranscriptParser};
use crate::drivers::claude::ClaudeTranscriptParser;
use crate::drivers::codex::{CodexStreamDecoder, CodexTranscriptParser};
use crate::ir::{TokenUsage, TranscriptDocument, UsageTurn};
use crate::manifest::AgentDescriptor;

/// Independent Trae CLI driver (`traecli` / `traex`), decoupling TraeCli from hard-wiring
/// to Codex while reusing the shared Codex JSONL decoder and handling TraeCli's transcript variants.
pub struct TraeCliDriver {
    descriptor: AgentDescriptor,
    transcript_parser: TraeCliTranscriptParser,
}

impl TraeCliDriver {
    pub fn new(descriptor: AgentDescriptor) -> Self {
        Self {
            descriptor,
            transcript_parser: TraeCliTranscriptParser,
        }
    }
}

impl AgentDriver for TraeCliDriver {
    fn id(&self) -> &str {
        &self.descriptor.id
    }

    fn descriptor(&self) -> &AgentDescriptor {
        &self.descriptor
    }

    fn create_stream_decoder(&self) -> Box<dyn StreamDecoder> {
        Box::new(CodexStreamDecoder::new("traecli"))
    }

    fn transcript_parser(&self) -> Option<&dyn TranscriptParser> {
        Some(&self.transcript_parser)
    }
}

pub struct TraeCliTranscriptParser;

impl TranscriptParser for TraeCliTranscriptParser {
    fn parse_token_usage(&self, path: &Path) -> Option<TokenUsage> {
        if path.extension().and_then(|e| e.to_str()) == Some("jsonl") {
            CodexTranscriptParser::parse_codex_usage(path)
                .or_else(|| ClaudeTranscriptParser::parse_claude_like_usage(path))
        } else {
            ClaudeTranscriptParser::parse_claude_like_usage(path)
        }
    }

    fn parse_token_usage_turns(&self, path: &Path, fallback_epoch_secs: f64) -> Vec<UsageTurn> {
        if path.extension().and_then(|e| e.to_str()) == Some("jsonl") {
            let codex = CodexTranscriptParser::parse_codex_turns(path, fallback_epoch_secs);
            if !codex.is_empty() {
                return codex;
            }
        }
        ClaudeTranscriptParser::parse_claude_like_turns(path, fallback_epoch_secs)
    }

    fn parse_transcript(&self, path: &Path) -> Option<TranscriptDocument> {
        if path.extension().and_then(|e| e.to_str()) == Some("jsonl") {
            CodexTranscriptParser::parse_codex_transcript("traecli", path)
                .or_else(|| ClaudeTranscriptParser::parse_claude_like_transcript("traecli", path))
        } else {
            ClaudeTranscriptParser::parse_claude_like_transcript("traecli", path)
        }
    }
}
