//! Half-open word range types shared between terminal word selection and
//! platform linguistic word segmenters.

/// Half-open character range `[start, end)` returned by a `WordSegmenter`.
pub const WordRange = struct {
    start: usize,
    end: usize,
};

/// Optional linguistic word segmenter used by `Screen.selectWordSegmented` to
/// refine a contiguous non-boundary run (for example, Chinese/Japanese text
/// that has no spaces between words) into the word containing `index`.
pub const WordSegmenter = *const fn (
    codepoints: []const u21,
    index: usize,
) ?WordRange;
