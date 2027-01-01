//! Bounded remote terminal VT snapshot/delta stream ring buffer with SHA-256
//! frame deduplication and resume evaluation.

use std::collections::VecDeque;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::e2ee::encode_b64;

pub const DEFAULT_STREAM_MAX_FRAMES: usize = 64;
pub const DEFAULT_STREAM_MAX_BYTES: usize = 256 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalStreamFrame {
    pub kind: String,
    pub stream_token: String,
    pub seq: u64,
    pub data: Vec<u8>,
    pub cols: u16,
    pub rows: u16,
}

impl TerminalStreamFrame {
    pub fn to_wire_json(&self) -> serde_json::Value {
        serde_json::json!({
            "type": self.kind,
            "data": encode_b64(&self.data),
            "cols": self.cols,
            "rows": self.rows,
            "seq": self.seq,
            "stream_token": self.stream_token,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TerminalStreamResumeDecision {
    Resumed(Vec<TerminalStreamFrame>),
    NeedsSnapshot,
}

#[derive(Debug, Clone)]
pub struct TerminalStreamBuffer {
    pub max_frames: usize,
    pub max_bytes: usize,
    stream_token: String,
    latest_seq: u64,
    baseline_seq: u64,
    last_cols: u16,
    last_rows: u16,
    last_snapshot: Option<TerminalStreamFrame>,
    last_frame_digest: Option<[u8; 32]>,
    history: VecDeque<TerminalStreamFrame>,
    history_bytes: usize,
}

impl TerminalStreamBuffer {
    pub fn new(stream_token: String, max_frames: usize, max_bytes: usize) -> Self {
        Self {
            max_frames: max_frames.max(1),
            max_bytes: max_bytes.max(1024),
            stream_token,
            latest_seq: 0,
            baseline_seq: 0,
            last_cols: 0,
            last_rows: 0,
            last_snapshot: None,
            last_frame_digest: None,
            history: VecDeque::new(),
            history_bytes: 0,
        }
    }

    pub fn stream_token(&self) -> &str {
        &self.stream_token
    }

    pub fn latest_seq(&self) -> u64 {
        self.latest_seq
    }

    pub fn baseline_seq(&self) -> u64 {
        self.baseline_seq
    }

    pub fn last_snapshot(&self) -> Option<&TerminalStreamFrame> {
        self.last_snapshot.as_ref()
    }

    fn digest(kind: &str, cols: u16, rows: u16, data: &[u8]) -> [u8; 32] {
        let mut hasher = Sha256::new();
        hasher.update(kind.as_bytes());
        hasher.update(format!(":{cols}x{rows}:").as_bytes());
        hasher.update(data);
        let out = hasher.finalize();
        let mut arr = [0u8; 32];
        arr.copy_from_slice(&out);
        arr
    }

    pub fn record_snapshot(
        &mut self,
        data: Vec<u8>,
        cols: u16,
        rows: u16,
    ) -> TerminalStreamFrame {
        self.latest_seq += 1;
        self.baseline_seq = self.latest_seq;
        self.last_cols = cols;
        self.last_rows = rows;
        self.history.clear();
        self.history_bytes = 0;
        let digest = Self::digest("snapshot", cols, rows, &data);
        let frame = TerminalStreamFrame {
            kind: "snapshot".to_string(),
            stream_token: self.stream_token.clone(),
            seq: self.latest_seq,
            data,
            cols,
            rows,
        };
        self.last_snapshot = Some(frame.clone());
        self.last_frame_digest = Some(digest);
        frame
    }

    pub fn record_delta(
        &mut self,
        data: Vec<u8>,
        cols: u16,
        rows: u16,
    ) -> Option<TerminalStreamFrame> {
        let digest = Self::digest("delta", cols, rows, &data);
        if self.last_frame_digest == Some(digest)
            && self.last_cols == cols
            && self.last_rows == rows
        {
            return None;
        }
        self.latest_seq += 1;
        self.last_cols = cols;
        self.last_rows = rows;
        self.last_frame_digest = Some(digest);
        let data_len = data.len();
        let frame = TerminalStreamFrame {
            kind: "delta".to_string(),
            stream_token: self.stream_token.clone(),
            seq: self.latest_seq,
            data,
            cols,
            rows,
        };
        self.history.push_back(frame.clone());
        self.history_bytes += data_len;
        while self.history.len() > self.max_frames
            || (self.history.len() > 1 && self.history_bytes > self.max_bytes)
        {
            if let Some(removed) = self.history.pop_front() {
                self.history_bytes = self.history_bytes.saturating_sub(removed.data.len());
            }
        }
        Some(frame)
    }

    pub fn evaluate_resume(
        &self,
        client_token: &str,
        client_seq: u64,
    ) -> TerminalStreamResumeDecision {
        if client_token.is_empty()
            || client_token != self.stream_token
            || self.baseline_seq == 0
            || client_seq < self.baseline_seq
            || client_seq > self.latest_seq
        {
            return TerminalStreamResumeDecision::NeedsSnapshot;
        }
        if client_seq == self.latest_seq {
            return TerminalStreamResumeDecision::Resumed(Vec::new());
        }
        let needed_first = client_seq + 1;
        let Some(first_buffered) = self.history.front().map(|f| f.seq) else {
            return TerminalStreamResumeDecision::NeedsSnapshot;
        };
        let Some(last_buffered) = self.history.back().map(|f| f.seq) else {
            return TerminalStreamResumeDecision::NeedsSnapshot;
        };
        if needed_first < first_buffered || last_buffered != self.latest_seq {
            return TerminalStreamResumeDecision::NeedsSnapshot;
        }
        let missed: Vec<TerminalStreamFrame> = self
            .history
            .iter()
            .filter(|f| f.seq >= needed_first)
            .cloned()
            .collect();
        let expected_len = (self.latest_seq - client_seq) as usize;
        if missed.len() != expected_len
            || missed.first().map(|f| f.seq) != Some(needed_first)
            || missed.last().map(|f| f.seq) != Some(self.latest_seq)
        {
            return TerminalStreamResumeDecision::NeedsSnapshot;
        }
        TerminalStreamResumeDecision::Resumed(missed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stream_buffer_deduplicates_and_resumes_missed_deltas() {
        let mut buf = TerminalStreamBuffer::new("tok-1".into(), 4, 4096);
        let snap = buf.record_snapshot(b"hello".to_vec(), 80, 24);
        assert_eq!(snap.seq, 1);

        let d1 = buf.record_delta(b"world".to_vec(), 80, 24).unwrap();
        assert_eq!(d1.seq, 2);
        // Identical delta is skipped
        assert!(buf.record_delta(b"world".to_vec(), 80, 24).is_none());

        let d2 = buf.record_delta(b"next".to_vec(), 80, 24).unwrap();
        assert_eq!(d2.seq, 3);

        assert_eq!(
            buf.evaluate_resume("tok-1", 1),
            TerminalStreamResumeDecision::Resumed(vec![d1.clone(), d2.clone()])
        );
        assert_eq!(
            buf.evaluate_resume("tok-1", 3),
            TerminalStreamResumeDecision::Resumed(vec![])
        );
        assert_eq!(
            buf.evaluate_resume("wrong", 1),
            TerminalStreamResumeDecision::NeedsSnapshot
        );
    }
}
