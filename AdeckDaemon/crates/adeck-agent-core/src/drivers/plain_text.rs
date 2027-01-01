use crate::driver::{AgentDriver, StreamDecoder, StreamState};
use crate::ir::{CanonicalEvent, StreamFinishResult};
use crate::manifest::AgentDescriptor;

pub struct PlainTextDriver {
    descriptor: AgentDescriptor,
}

impl PlainTextDriver {
    pub fn new(descriptor: AgentDescriptor) -> Self {
        Self { descriptor }
    }
}

impl AgentDriver for PlainTextDriver {
    fn id(&self) -> &str {
        &self.descriptor.id
    }

    fn descriptor(&self) -> &AgentDescriptor {
        &self.descriptor
    }

    fn create_stream_decoder(&self) -> Box<dyn StreamDecoder> {
        Box::new(PlainTextStreamDecoder::new())
    }
}

pub struct PlainTextStreamDecoder {
    state: StreamState,
}

impl PlainTextStreamDecoder {
    pub fn new() -> Self {
        Self {
            state: StreamState::new("plain_text"),
        }
    }
}

impl Default for PlainTextStreamDecoder {
    fn default() -> Self {
        Self::new()
    }
}

impl StreamDecoder for PlainTextStreamDecoder {
    fn push_chunk(&mut self, chunk: &str) -> Vec<CanonicalEvent> {
        if chunk.is_empty() {
            return Vec::new();
        }
        self.state.raw_stdout.push_str(chunk);
        let mut out = Vec::new();
        self.state.append_delta(chunk, &mut out);
        out
    }

    fn push_line(&mut self, line: &str) -> Vec<CanonicalEvent> {
        self.state.record_raw_line(line);
        let delta = if self.state.accumulated.is_empty() {
            line.to_string()
        } else {
            format!("\n{line}")
        };
        if delta.is_empty() {
            return Vec::new();
        }
        let mut out = Vec::new();
        self.state.append_delta(&delta, &mut out);
        out
    }

    fn accumulated_len(&self) -> usize {
        self.state.accumulated.len()
    }

    fn finish(self: Box<Self>, stderr: &str) -> StreamFinishResult {
        self.state.finish(stderr)
    }
}
