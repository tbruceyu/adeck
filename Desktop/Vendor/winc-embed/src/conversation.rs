//! Native single-surface Winc conversation renderer (`ContentMode::Conversation`).
//!
//! Renders an entire AI Agent conversation thread (user prompt bubbles, interleaved
//! collapsible tool-activity groups, full Winc Markdown assistant responses, changed-files
//! cards, status indicators, and load-earlier banners) inside a single viewport-virtualized
//! `winc-render` surface with:
//!
//! - **O(1) GPU memory**: only the visible viewport is rasterized into a single double-buffered
//!   `IOSurface` pair regardless of thread length.
//! - **O(log N + visible) frame time**: binary-searched item visibility plus per-item
//!   content-hash layout memoization (`winc_typeset::Memo` + cached `Markdown` ASTs), so live
//!   token streaming or toggling one tool group only re-lays out that single item.
//! - **Unified continuous text selection**: every item participates in one linear character
//!   coordinate space so drag-selection smoothly crosses user prompts, tool-group headers
//!   (e.g. `Worked for 1m 14s · 3 commands >`), expanded tool rows, assistant Markdown blocks,
//!   and changed-files cards without breaking.
//! - **Click-vs-drag disambiguation**: clicking a tool header or link triggers its action,
//!   while pressing and dragging > 3.5 pt seamlessly starts text selection right across it.
//! - **Unified search**: a single `winc_search::Matcher` pass indexes every item consistently.

use std::collections::{HashMap, HashSet};
use std::f32::consts::PI;
use std::hash::{Hash, Hasher};
use std::ops::{ControlFlow, Range};
use std::path::PathBuf;
use std::sync::Arc;

use winc_preview::markdown::{Block, Markdown};
use winc_render::{Color, Faux, FontKind, Frame, Rect, Stroke};
use winc_search::{Matcher, Options as SearchOptions};
use winc_typeset::{
    Colors as TypesetColors, Cx, DETAILS, Env, ImageSlot, Item, LaidBlock, Memo, Out,
    SCROLL_BAR_ROOM, margins,
};

use crate::palette::Palette;
use crate::preview::{
    MarkdownSearchSpec, PendingAction, WincActionKind, WincCursorKind, draw_search_highlight,
    expand_table_details, measure_prefix, percent_decode, shift_stroke,
};

const WIRE_MAGIC: &[u8; 4] = b"WCV1";
const DRAG_THRESHOLD: f32 = 3.5;
const FAUX_NONE: Faux = Faux { bold: false, italic: false };
const FAUX_BOLD: Faux = Faux { bold: true, italic: false };

// ============================================================================
// Wire Model & Binary Decoder
// ============================================================================

#[derive(Debug, Clone)]
pub struct ConvAttachment {
    pub id: String,
    pub ordinal: u32,
    pub path: String,
    pub label: String,
}

#[derive(Debug, Clone)]
pub struct ConvFileAttachment {
    pub id: String,
    pub path: String,
    pub name: String,
    pub subtitle: String,
    pub is_dir: bool,
}

#[derive(Debug, Clone)]
pub struct ConvToolStep {
    pub id: String,
    pub category: u8, // 0=command, 1=read, 2=search, 3=edit, 4=other
    pub status: u8,   // 0=completed, 1=running, 2=failed
    pub title: String,
    pub subtitle: String,
    pub preview_path: String,
    pub is_expanded: bool,
    pub input_label: String,
    pub input_text: String,
    pub output_label: String,
    pub output_text: String,
    pub empty_output_label: String,
}

#[derive(Debug, Clone)]
pub struct ConvChangedFile {
    pub diff_id: String,
    pub file_name: String,
    pub parent_dir: String,
    pub full_path: String,
    pub preview_path: String,
    pub ext_badge: String,
    pub badge_rgb: u32,
    pub is_deleted: bool,
    pub deleted_label: String,
    pub additions: u32,
    pub deletions: u32,
}

#[derive(Debug, Clone)]
pub struct ConvSubagentRun {
    pub subagent_id: String,
    pub status: u8, // 0=completed, 1=running, 2=stopped, 3=failed
    pub display_name: String,
    pub description: String,
    pub duration: String,
    pub file_count: u32,
    pub files_label: String,
    pub additions: u32,
    pub deletions: u32,
    pub can_open: bool,
}

#[derive(Debug, Clone)]
pub struct ConvChecklistStep {
    pub title: String,
    /// 0=pending, 1=in_progress, 2=completed, 3=failed, 4=skipped
    pub status: u8,
}

#[derive(Debug, Clone)]
pub enum ConvItemKind {
    LoadEarlierBanner {
        label: String,
        loading: bool,
    },
    UserBubble {
        text: String,
        copy_text: String,
        timestamp: String,
        expand_label: String,
        copied: bool,
        attachments: Vec<ConvAttachment>,
        file_attachments: Vec<ConvFileAttachment>,
        steer_label: String,
    },
    AssistantMarkdown {
        markdown: String,
        copy_markdown: String,
        font_scale: f32,
        expand_label: String,
        footer_meta: String,
    },
    ToolGroup {
        summary: String,
        is_running: bool,
        is_expanded: bool,
        steps: Vec<ConvToolStep>,
    },
    ChangedFilesCard {
        title: String,
        additions: u32,
        deletions: u32,
        view_diff_label: String,
        footer_toggle_label: String,
        files: Vec<ConvChangedFile>,
    },
    StatusRow {
        kind: u8, // 0=working_spinner, 1=waiting_dot, 2=muted_info
        text: String,
    },
    SubagentsCard {
        title: String,
        running_label: String,
        files_summary: String,
        additions: u32,
        deletions: u32,
        has_diff_stats: bool,
        view_diff_label: String,
        footer_toggle_label: String,
        runs: Vec<ConvSubagentRun>,
    },
    ChecklistCard {
        count_label: String,
        summary: String,
        explanation: String,
        progress: f32,
        /// 0=neutral, 1=active, 2=completed, 3=failed
        tone: u8,
        is_running: bool,
        is_expanded: bool,
        steps: Vec<ConvChecklistStep>,
    },
}

#[derive(Debug, Clone)]
pub struct ConvItem {
    pub id: String,
    pub turn_id: String,
    pub spacing_top: f32,
    pub content_hash: u64,
    pub kind: ConvItemKind,
}

#[derive(Debug, Clone)]
pub struct ConvDocument {
    pub base_dir: Option<PathBuf>,
    pub max_col_width: f32,
    pub pad_x: f32,
    pub pad_top: f32,
    pub pad_bottom: f32,
    pub custom_bg_rgb: Option<u32>,
    pub items: Vec<ConvItem>,
}

struct BinReader<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> BinReader<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }

    fn read_bytes(&mut self, n: usize) -> Option<&'a [u8]> {
        let end = self.pos.checked_add(n)?;
        if end > self.data.len() {
            return None;
        }
        let slice = &self.data[self.pos..end];
        self.pos = end;
        Some(slice)
    }

    fn u8(&mut self) -> Option<u8> {
        Some(self.read_bytes(1)?[0])
    }

    fn bool(&mut self) -> Option<bool> {
        Some(self.u8()? != 0)
    }

    fn u32(&mut self) -> Option<u32> {
        let b = self.read_bytes(4)?;
        Some(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    fn f32(&mut self) -> Option<f32> {
        Some(f32::from_bits(self.u32()?))
    }

    fn str(&mut self) -> Option<String> {
        let len = self.u32()? as usize;
        let bytes = self.read_bytes(len)?;
        Some(String::from_utf8_lossy(bytes).into_owned())
    }
}

pub fn decode_document(bytes: &[u8]) -> Option<ConvDocument> {
    let mut r = BinReader::new(bytes);
    let magic = r.read_bytes(4)?;
    if magic != WIRE_MAGIC {
        return None;
    }
    let base_dir_str = r.str()?;
    let base_dir = if base_dir_str.is_empty() {
        None
    } else {
        Some(PathBuf::from(base_dir_str))
    };
    let max_col_width = r.f32()?.clamp(320.0, 2400.0);
    let pad_x = r.f32()?.clamp(0.0, 120.0);
    let pad_top = r.f32()?.clamp(0.0, 120.0);
    let pad_bottom = r.f32()?.clamp(0.0, 160.0);
    let has_custom_bg = r.bool()?;
    let custom_bg_val = r.u32()?;
    let custom_bg_rgb = has_custom_bg.then_some(custom_bg_val);

    let item_count = r.u32()? as usize;
    if item_count > 100_000 {
        return None;
    }
    let mut items = Vec::with_capacity(item_count.min(4096));

    for _ in 0..item_count {
        let item_start = r.pos;
        let kind_tag = r.u8()?;
        let id = r.str()?;
        let turn_id = r.str()?;
        let spacing_top = r.f32()?.clamp(0.0, 120.0);

        let kind = match kind_tag {
            1 => {
                let label = r.str()?;
                let loading = r.bool()?;
                ConvItemKind::LoadEarlierBanner { label, loading }
            }
            2 => {
                let text = r.str()?;
                let copy_text = r.str()?;
                let timestamp = r.str()?;
                let expand_label = r.str()?;
                let copied = r.bool()?;
                let att_count = r.u32()? as usize;
                let mut attachments = Vec::with_capacity(att_count.min(64));
                for _ in 0..att_count {
                    attachments.push(ConvAttachment {
                        id: r.str()?,
                        ordinal: r.u32()?,
                        path: r.str()?,
                        label: r.str()?,
                    });
                }
                let file_count = r.u32()? as usize;
                let mut file_attachments = Vec::with_capacity(file_count.min(64));
                for _ in 0..file_count {
                    file_attachments.push(ConvFileAttachment {
                        id: r.str()?,
                        path: r.str()?,
                        name: r.str()?,
                        subtitle: r.str()?,
                        is_dir: r.bool()?,
                    });
                }
                let steer_label = r.str()?;
                ConvItemKind::UserBubble {
                    text,
                    copy_text,
                    timestamp,
                    expand_label,
                    copied,
                    attachments,
                    file_attachments,
                    steer_label,
                }
            }
            3 => {
                let markdown = r.str()?;
                let copy_markdown = r.str()?;
                let font_scale = r.f32()?.clamp(0.6, 1.5);
                let expand_label = r.str()?;
                let footer_meta = r.str()?;
                ConvItemKind::AssistantMarkdown {
                    markdown,
                    copy_markdown,
                    font_scale,
                    expand_label,
                    footer_meta,
                }
            }
            4 => {
                let summary = r.str()?;
                let is_running = r.bool()?;
                let is_expanded = r.bool()?;
                let step_count = r.u32()? as usize;
                let mut steps = Vec::with_capacity(step_count.min(512));
                for _ in 0..step_count {
                    steps.push(ConvToolStep {
                        id: r.str()?,
                        category: r.u8()?,
                        status: r.u8()?,
                        title: r.str()?,
                        subtitle: r.str()?,
                        preview_path: r.str()?,
                        is_expanded: r.bool()?,
                        input_label: r.str()?,
                        input_text: r.str()?,
                        output_label: r.str()?,
                        output_text: r.str()?,
                        empty_output_label: r.str()?,
                    });
                }
                ConvItemKind::ToolGroup {
                    summary,
                    is_running,
                    is_expanded,
                    steps,
                }
            }
            5 => {
                let title = r.str()?;
                let additions = r.u32()?;
                let deletions = r.u32()?;
                let view_diff_label = r.str()?;
                let footer_toggle_label = r.str()?;
                let file_count = r.u32()? as usize;
                let mut files = Vec::with_capacity(file_count.min(512));
                for _ in 0..file_count {
                    files.push(ConvChangedFile {
                        diff_id: r.str()?,
                        file_name: r.str()?,
                        parent_dir: r.str()?,
                        full_path: r.str()?,
                        preview_path: r.str()?,
                        ext_badge: r.str()?,
                        badge_rgb: r.u32()?,
                        is_deleted: r.bool()?,
                        deleted_label: r.str()?,
                        additions: r.u32()?,
                        deletions: r.u32()?,
                    });
                }
                ConvItemKind::ChangedFilesCard {
                    title,
                    additions,
                    deletions,
                    view_diff_label,
                    footer_toggle_label,
                    files,
                }
            }
            6 => {
                let skind = r.u8()?;
                let text = r.str()?;
                ConvItemKind::StatusRow { kind: skind, text }
            }
            7 => {
                let title = r.str()?;
                let running_label = r.str()?;
                let files_summary = r.str()?;
                let additions = r.u32()?;
                let deletions = r.u32()?;
                let has_diff_stats = r.bool()?;
                let view_diff_label = r.str()?;
                let footer_toggle_label = r.str()?;
                let run_count = r.u32()? as usize;
                let mut runs = Vec::with_capacity(run_count.min(256));
                for _ in 0..run_count {
                    runs.push(ConvSubagentRun {
                        subagent_id: r.str()?,
                        status: r.u8()?,
                        display_name: r.str()?,
                        description: r.str()?,
                        duration: r.str()?,
                        file_count: r.u32()?,
                        files_label: r.str()?,
                        additions: r.u32()?,
                        deletions: r.u32()?,
                        can_open: r.bool()?,
                    });
                }
                ConvItemKind::SubagentsCard {
                    title,
                    running_label,
                    files_summary,
                    additions,
                    deletions,
                    has_diff_stats,
                    view_diff_label,
                    footer_toggle_label,
                    runs,
                }
            }
            8 => {
                let count_label = r.str()?;
                let summary = r.str()?;
                let explanation = r.str()?;
                let progress = r.f32()?.clamp(0.0, 1.0);
                let tone = r.u8()?;
                let is_running = r.bool()?;
                let is_expanded = r.bool()?;
                let step_count = r.u32()? as usize;
                let mut steps = Vec::with_capacity(step_count.min(256));
                for _ in 0..step_count {
                    steps.push(ConvChecklistStep {
                        title: r.str()?,
                        status: r.u8()?,
                    });
                }
                ConvItemKind::ChecklistCard {
                    count_label,
                    summary,
                    explanation,
                    progress,
                    tone,
                    is_running,
                    is_expanded,
                    steps,
                }
            }
            _ => return None,
        };

        let item_end = r.pos;
        let content_hash = hash_bytes(&bytes[item_start..item_end]);
        items.push(ConvItem {
            id,
            turn_id,
            spacing_top,
            content_hash,
            kind,
        });
    }

    Some(ConvDocument {
        base_dir,
        max_col_width,
        pad_x,
        pad_top,
        pad_bottom,
        custom_bg_rgb,
        items,
    })
}

fn hash_bytes(bytes: &[u8]) -> u64 {
    let mut h = std::collections::hash_map::DefaultHasher::new();
    bytes.hash(&mut h);
    h.finish()
}

// ============================================================================
// Conversation Theme Palette (matches Adeck Codex Desktop dark/light)
// ============================================================================

#[derive(Debug, Clone, Copy)]
struct ConvPalette {
    canvas_bg: Color,
    user_bubble_bg: Color,
    card_bg: Color,
    card_header_bg: Color,
    code_bg: Color,
    hover_bg: Color,
    border: Color,
    rail: Color,
    text_primary: Color,
    text_secondary: Color,
    text_dim: Color,
    diff_added: Color,
    diff_deleted: Color,
    waiting_dot: Color,
    highlight_fg: Color,
}

impl ConvPalette {
    fn for_theme(dark: bool, custom_bg_rgb: Option<u32>) -> Self {
        let base_rgb = crate::palette::resolve_surface_bg(dark, custom_bg_rgb);
        let luma = crate::palette::rgb_luma(base_rgb);
        if dark {
            let code_rgb = if luma < 0.04 {
                crate::palette::mix_rgb(base_rgb, 0xFFFFFF, 0.03)
            } else {
                crate::palette::mix_rgb(base_rgb, 0x000000, 0.16)
            };
            let card_rgb = crate::palette::mix_rgb(base_rgb, 0xFFFFFF, 0.042);
            let card_header_rgb = crate::palette::mix_rgb(base_rgb, 0xFFFFFF, 0.068);
            let user_bubble_rgb = crate::palette::mix_rgb(base_rgb, 0xFFFFFF, 0.085);
            let text_primary_rgb = 0xE6EAF2;
            let text_secondary_rgb = crate::palette::mix_rgb(text_primary_rgb, base_rgb, 0.36);
            let text_dim_rgb = crate::palette::mix_rgb(text_primary_rgb, base_rgb, 0.56);
            Self {
                canvas_bg: Color::hex(base_rgb),
                user_bubble_bg: Color::hex(user_bubble_rgb),
                card_bg: Color::hex(card_rgb),
                card_header_bg: Color::hex(card_header_rgb),
                code_bg: Color::hex(code_rgb),
                hover_bg: Color::hex(0xFFFFFF).alpha(0.06),
                border: Color::hex(0xFFFFFF).alpha(0.09),
                rail: Color::hex(0xFFFFFF).alpha(0.12),
                text_primary: Color::hex(text_primary_rgb),
                text_secondary: Color::hex(text_secondary_rgb),
                text_dim: Color::hex(text_dim_rgb),
                diff_added: Color::hex(0x4ADE80),
                diff_deleted: Color::hex(0xF87171),
                waiting_dot: Color::hex(0xF59E0B),
                highlight_fg: Color::hex(0x7AE0F5),
            }
        } else {
            let is_near_white = luma > 0.96;
            let card_rgb = if is_near_white {
                crate::palette::mix_rgb(base_rgb, 0x000000, 0.025)
            } else {
                crate::palette::mix_rgb(base_rgb, 0xFFFFFF, 0.55)
            };
            let card_header_rgb = if is_near_white {
                crate::palette::mix_rgb(base_rgb, 0x000000, 0.045)
            } else {
                crate::palette::mix_rgb(base_rgb, 0x000000, 0.03)
            };
            let user_bubble_rgb = crate::palette::mix_rgb(base_rgb, 0x000000, 0.055);
            let code_rgb = crate::palette::mix_rgb(base_rgb, 0x000000, 0.042);
            let text_primary_rgb = 0x1F2328;
            let text_secondary_rgb = crate::palette::mix_rgb(text_primary_rgb, base_rgb, 0.36);
            let text_dim_rgb = crate::palette::mix_rgb(text_primary_rgb, base_rgb, 0.54);
            Self {
                canvas_bg: Color::hex(base_rgb),
                user_bubble_bg: Color::hex(user_bubble_rgb),
                card_bg: Color::hex(card_rgb),
                card_header_bg: Color::hex(card_header_rgb),
                code_bg: Color::hex(code_rgb),
                hover_bg: Color::hex(0x000000).alpha(0.045),
                border: Color::hex(0x000000).alpha(0.09),
                rail: Color::hex(0x000000).alpha(0.11),
                text_primary: Color::hex(text_primary_rgb),
                text_secondary: Color::hex(text_secondary_rgb),
                text_dim: Color::hex(text_dim_rgb),
                diff_added: Color::hex(0x15803D),
                diff_deleted: Color::hex(0xDC2626),
                waiting_dot: Color::hex(0xD97706),
                highlight_fg: Color::hex(0x1B7B9E),
            }
        }
    }
}

// ============================================================================
// Cached Per-Item Layout Structures
// ============================================================================

#[derive(Debug, Clone, PartialEq)]
struct ItemLayoutKey {
    col_w_bits: u32,
    font_size_bits: u32,
    dark: bool,
    custom_bg: Option<u32>,
    images_rev: u64,
    toggle_hash: u64,
}

#[inline]
fn scale_alpha(color: Color, factor: f32) -> Color {
    color.alpha(color.a * factor)
}

#[derive(Debug, Clone)]
enum ConvDrawOp {
    Rect {
        rect: Rect,
        color: Color,
    },
    Rounded {
        rect: Rect,
        color: Color,
        radius: f32,
    },
    RoundedCorners {
        rect: Rect,
        color: Color,
        radii: [f32; 4],
    },
    RoundedBorder {
        rect: Rect,
        color: Color,
        radius: f32,
        width: f32,
    },
    HoverFill {
        hit_rect: Rect,
        draw_rect: Rect,
        color: Color,
        radii: [f32; 4],
    },
    StrokeIcon {
        strokes: Vec<Stroke>,
        width: f32,
        color: Color,
        hover_rect: Option<Rect>,
        hover_color: Option<Color>,
        only_on_hover_rect: Option<Rect>,
    },
    CircleFill {
        cx: f32,
        cy: f32,
        r: f32,
        color: Color,
    },
    Spinner {
        cx: f32,
        cy: f32,
        r: f32,
        color: Color,
    },
    ImageThumb {
        rect: Rect,
        path: PathBuf,
        ordinal: u32,
    },
    /// Non-selectable UI label (buttons, badges, counts, hover footer timestamp).
    UiLabel {
        x: f32,
        baseline: f32,
        font: FontKind,
        faux: Faux,
        size: f32,
        text: Box<str>,
        color: Color,
        hover_rect: Option<Rect>,
        hover_color: Option<Color>,
        only_on_hover_rect: Option<Rect>,
        clip: Option<Rect>,
    },
}

#[derive(Debug, Clone)]
struct ConvTextRun {
    x: f32,
    baseline: f32,
    font: FontKind,
    faux: Faux,
    size: f32,
    color: Color,
    hover_rect: Option<Rect>,
    hover_color: Option<Color>,
    text: Box<str>,
    char_start: usize,
    advances: Box<[f32]>,
    clip: Option<Rect>,
    strikethrough: bool,
    strike_color: Color,
}

#[derive(Debug, Clone)]
enum ConvHitAction {
    LoadEarlier,
    TogglePromptExpand { turn_id: String },
    CopyPrompt { turn_id: String },
    SteerPrompt { turn_id: String },
    OpenImage { turn_id: String, attachment_id: String },
    ToggleMessageExpand { turn_id: String, block_id: String },
    ToggleToolGroup { turn_id: String, group_id: String },
    ToggleToolStep { turn_id: String, tool_id: String },
    OpenFile { path: String },
    OpenDiff { turn_id: String, diff_id: String },
    ToggleDiffCard { turn_id: String },
    OpenSubagent { turn_id: String, subagent_id: String },
    OpenSubagentDiff { turn_id: String, subagent_id: String },
    OpenTurnSubagentsDiff { turn_id: String },
    ToggleSubagentsCard { turn_id: String },
    ToggleChecklistCard { turn_id: String },
}

#[derive(Debug, Clone)]
struct ConvHitBox {
    rect: Rect,
    action: ConvHitAction,
    /// When true, dragging past `DRAG_THRESHOLD` converts the press into text selection.
    allows_drag_select: bool,
}

#[derive(Debug, Clone)]
struct ConvContextBox {
    rect: Rect,
    /// Tab-separated descriptor returned by `hit_context`:
    /// e.g. `"prompt\t<turn_id>"`, `"assistant\t<turn_id>\t<block_id>"`,
    /// `"tool_group\t<turn_id>\t<group_id>"`, `"tool_step\t<turn_id>\t<tool_id>"`,
    /// `"diff_file\t<turn_id>\t<diff_id>"`, `"image\t<turn_id>\t<attachment_id>"`.
    descriptor: String,
}

#[derive(Debug, Clone)]
enum PendingClick {
    Hit(ConvHitAction),
    MdLink { item_id: String, url: Arc<str> },
    CodeCopy { text: Arc<str> },
}

struct ItemCacheEntry {
    content_hash: u64,
    layout_key: Option<ItemLayoutKey>,
    parsed_md: Option<Markdown>,
    memo: Memo,
    height: f32,
    char_count: usize,
    plain_text: String,
    chrome: Vec<ConvDrawOp>,
    text_runs: Vec<ConvTextRun>,
    blocks: Vec<LaidBlock>,
    block_tops: Vec<f32>,
    block_char_starts: Vec<usize>,
    md_y_offset: f32,
    hits: Vec<ConvHitBox>,
    contexts: Vec<ConvContextBox>,
    /// Laid-out user prompt bubble rect in item-local coordinates (for jump-to-turn flash).
    prompt_bubble_rect: Option<Rect>,
    has_spinner: bool,
}

impl ItemCacheEntry {
    fn new(content_hash: u64) -> Self {
        Self {
            content_hash,
            layout_key: None,
            parsed_md: None,
            memo: Memo::default(),
            height: 0.0,
            char_count: 0,
            plain_text: String::new(),
            chrome: Vec::new(),
            text_runs: Vec::new(),
            blocks: Vec::new(),
            block_tops: Vec::new(),
            block_char_starts: Vec::new(),
            md_y_offset: 0.0,
            hits: Vec::new(),
            contexts: Vec::new(),
            prompt_bubble_rect: None,
            has_spinner: false,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
struct ConvSearchCacheKey {
    doc_revision: u64,
    layout_rev: u64,
    query: String,
    case_sensitive: bool,
    whole_word: bool,
    regex: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ConvSearchMatch {
    item_idx: usize,
    /// `None` => match inside `text_runs` (`plain_text`); `Some(bi)` => match inside `blocks[bi]`.
    block_idx: Option<usize>,
    char_start: usize,
    char_end: usize,
}

// ============================================================================
// Main Conversation Renderer State
// ============================================================================

pub struct ConversationView {
    doc: ConvDocument,
    doc_revision: u64,
    layout_rev: u64,
    cache: HashMap<String, ItemCacheEntry>,
    item_tops: Vec<f32>,
    item_heights: Vec<f32>,
    item_char_starts: Vec<usize>,
    /// Ordered `(turn_id, top_y)` anchors populated during `ensure_layout` for
    /// O(log T) active-turn tracking and O(1) turn jump scrolling.
    turn_tops: Vec<(String, f32)>,
    total_chars: usize,
    total_height: f32,
    pub scroll_y: f32,
    /// Horizontal scroll offsets keyed by `(item_idx, block_idx, scroller_idx)`.
    hscroll: HashMap<(usize, usize, usize), f32>,
    images: HashMap<PathBuf, ImageSlot>,
    images_rev: u64,
    toggled_details: HashMap<String, HashSet<u64>>,
    last_area: Rect,
    last_col_x: f32,
    last_col_w: f32,
    last_font_size: f32,
    last_dark: bool,
    /// Dynamic interactive hits collected for the current visible frame (Markdown links / code copy).
    frame_md_links: Vec<(Rect, usize, Arc<str>)>,
    frame_code_copy: Option<(Rect, Arc<str>)>,
    selection: Option<(usize, usize)>,
    selecting: bool,
    mouse_down_pos: Option<(f32, f32)>,
    drag_anchor: Option<usize>,
    pending_click: Option<PendingClick>,
    has_active_spinner: bool,
    spinner_phase: f32,
    search_cache_key: Option<ConvSearchCacheKey>,
    search_matches: Vec<ConvSearchMatch>,
    item_run_match_ranges: Vec<Range<usize>>,
    item_block_match_ranges: Vec<Vec<Range<usize>>>,
    search_has_error: bool,
}

impl ConversationView {
    pub fn new(doc: ConvDocument) -> Self {
        Self {
            doc,
            doc_revision: 1,
            layout_rev: 0,
            cache: HashMap::new(),
            item_tops: Vec::new(),
            item_heights: Vec::new(),
            item_char_starts: Vec::new(),
            turn_tops: Vec::new(),
            total_chars: 0,
            total_height: 0.0,
            scroll_y: 0.0,
            hscroll: HashMap::new(),
            images: HashMap::new(),
            images_rev: 0,
            toggled_details: HashMap::new(),
            last_area: Rect::new(0.0, 0.0, 0.0, 0.0),
            last_col_x: 0.0,
            last_col_w: 0.0,
            last_font_size: 13.5,
            last_dark: true,
            frame_md_links: Vec::new(),
            frame_code_copy: None,
            selection: None,
            selecting: false,
            mouse_down_pos: None,
            drag_anchor: None,
            pending_click: None,
            has_active_spinner: false,
            spinner_phase: 0.0,
            search_cache_key: None,
            search_matches: Vec::new(),
            item_run_match_ranges: Vec::new(),
            item_block_match_ranges: Vec::new(),
            search_has_error: false,
        }
    }

    /// Replaces the conversation document while retaining cached layouts for every
    /// unchanged item ID (O(1) per unchanged item during live streaming or toggles).
    pub fn update_document(&mut self, doc: ConvDocument) {
        let mut live_ids: HashSet<&str> = HashSet::with_capacity(doc.items.len());
        for item in &doc.items {
            live_ids.insert(item.id.as_str());
        }
        self.cache.retain(|k, _| live_ids.contains(k.as_str()));
        self.toggled_details
            .retain(|k, _| live_ids.contains(k.as_str()));
        self.doc = doc;
        self.doc_revision = self.doc_revision.wrapping_add(1);
        self.search_cache_key = None;
        self.frame_md_links.clear();
        self.frame_code_copy = None;
        // Clamp any active selection after document shrinks/changes.
        self.pending_click = None;
    }

    pub fn set_scroll_y(&mut self, scroll_y: f32) {
        // Allow signed scroll_y so macOS NSScrollView elastic rubber-banding renders smoothly.
        self.scroll_y = scroll_y;
    }

    pub fn set_spinner_phase(&mut self, phase: f32) {
        self.spinner_phase = phase;
    }

    pub fn has_active_spinner(&self) -> bool {
        self.has_active_spinner
    }

    pub fn total_height(&self) -> f32 {
        self.total_height
    }

    pub fn has_selection(&self) -> bool {
        self.selection.is_some_and(|(a, b)| a != b)
    }

    pub fn clear_selection(&mut self) {
        self.selection = None;
        self.selecting = false;
        self.pending_click = None;
    }

    pub fn select_all(&mut self) {
        if self.total_chars > 0 {
            self.selection = Some((0, self.total_chars));
            self.selecting = false;
        }
    }

    fn item_toggle_hash(&self, item_id: &str) -> u64 {
        let Some(toggled) = self.toggled_details.get(item_id) else {
            return 0;
        };
        if toggled.is_empty() {
            return 0;
        }
        let mut h = std::collections::hash_map::DefaultHasher::new();
        let mut ids: Vec<u64> = toggled.iter().copied().collect();
        ids.sort_unstable();
        ids.hash(&mut h);
        h.finish()
    }

    fn compute_column(&self, area: Rect) -> (f32, f32) {
        let pad = if area.w < 420.0 {
            self.doc.pad_x.min(14.0)
        } else {
            self.doc.pad_x
        };
        let col_w = (area.w - pad * 2.0).clamp(160.0, self.doc.max_col_width);
        let col_x = area.x + ((area.w - col_w) * 0.5).max(pad);
        (col_x, col_w)
    }

    fn load_wanted_images(&mut self, wanted: Vec<PathBuf>) -> bool {
        let mut loaded_any = false;
        for path in wanted {
            if self.images.contains_key(&path) {
                continue;
            }
            let result = if winc_preview::image::is_svg(&path) {
                std::fs::read_to_string(&path)
                    .map_err(|e| e.to_string())
                    .and_then(|txt| winc_preview::svg::load(&txt, path.parent(), None))
            } else {
                winc_preview::image::load(&path)
            };
            let slot = match result {
                Ok(pic) => ImageSlot::Ready {
                    width: pic.width,
                    height: pic.height,
                    density: pic.density.max(1),
                    picture: Some(Arc::new(pic)),
                    pixels: Vec::new(),
                    drawing: Vec::new(),
                },
                Err(_) => ImageSlot::Failed,
            };
            self.images.insert(path, slot);
            loaded_any = true;
        }
        if loaded_any {
            self.images_rev = self.images_rev.wrapping_add(1);
        }
        loaded_any
    }

    /// Ensures every item has an up-to-date layout for `(area.w, font_size, palette)`
    /// and updates global prefix sums (`item_tops`, `item_heights`, `item_char_starts`).
    pub fn ensure_layout(
        &mut self,
        frame: &mut Frame<'_>,
        area: Rect,
        font_size: f32,
        palette: &Palette,
    ) {
        let (col_x, col_w) = self.compute_column(area);
        self.last_area = area;
        self.last_col_x = col_x;
        self.last_col_w = col_w;
        self.last_font_size = font_size;
        self.last_dark = palette.dark;

        let conv_pal = ConvPalette::for_theme(palette.dark, self.doc.custom_bg_rgb);
        let base_font = font_size.clamp(11.0, 24.0);
        let empty_toggles: HashSet<u64> = HashSet::new();

        for _pass in 0..2 {
            let mut any_relaid = false;
            let mut wanted_images: Vec<PathBuf> = Vec::new();
            let mut has_spinner = false;

            let item_count = self.doc.items.len();
            self.item_tops.clear();
            self.item_heights.clear();
            self.item_char_starts.clear();
            self.turn_tops.clear();
            self.item_tops.reserve(item_count);
            self.item_heights.reserve(item_count);
            self.item_char_starts.reserve(item_count);

            let mut y = self.doc.pad_top;
            let mut total_chars = 0usize;

            for item_idx in 0..item_count {
                let item = &self.doc.items[item_idx];
                if item_idx > 0 {
                    y += item.spacing_top;
                }

                let layout_key = ItemLayoutKey {
                    col_w_bits: col_w.to_bits(),
                    font_size_bits: base_font.to_bits(),
                    dark: palette.dark,
                    custom_bg: self.doc.custom_bg_rgb,
                    images_rev: self.images_rev,
                    toggle_hash: self.item_toggle_hash(&item.id),
                };

                let needs_rebuild = match self.cache.get(&item.id) {
                    Some(entry) => {
                        entry.content_hash != item.content_hash
                            || entry.layout_key.as_ref() != Some(&layout_key)
                    }
                    None => true,
                };

                if needs_rebuild {
                    any_relaid = true;
                    let mut entry = self
                        .cache
                        .remove(&item.id)
                        .unwrap_or_else(|| ItemCacheEntry::new(item.content_hash));

                    let content_changed = entry.content_hash != item.content_hash;
                    entry.content_hash = item.content_hash;
                    if content_changed {
                        entry.parsed_md = None;
                    }

                    let item_toggles = self
                        .toggled_details
                        .get(&item.id)
                        .unwrap_or(&empty_toggles);

                    layout_item(
                        item,
                        &mut entry,
                        frame,
                        col_w,
                        base_font,
                        palette,
                        &conv_pal,
                        self.doc.base_dir.as_ref(),
                        &self.images,
                        item_toggles,
                        &mut wanted_images,
                    );
                    entry.layout_key = Some(layout_key);
                    self.cache.insert(item.id.clone(), entry);
                }

                let entry = self.cache.get(&item.id).expect("cached item");
                self.item_tops.push(y);
                self.item_heights.push(entry.height);
                self.item_char_starts.push(total_chars);
                if !item.turn_id.is_empty()
                    && self
                        .turn_tops
                        .last()
                        .map(|(last_id, _)| last_id != &item.turn_id)
                        .unwrap_or(true)
                {
                    self.turn_tops.push((item.turn_id.clone(), y));
                }
                if entry.has_spinner {
                    has_spinner = true;
                }
                y += entry.height;
                total_chars += entry.char_count + 1;
            }

            if !wanted_images.is_empty() && self.load_wanted_images(wanted_images) {
                continue;
            }

            self.total_height = (y + self.doc.pad_bottom).max(1.0);
            self.total_chars = total_chars;
            self.has_active_spinner = has_spinner;
            if any_relaid || self.layout_rev == 0 {
                self.layout_rev = self.layout_rev.wrapping_add(1);
                self.search_cache_key = None;
            }
            // Clamp selection if total_chars decreased.
            if let Some((a, b)) = self.selection {
                let na = a.min(self.total_chars);
                let nb = b.min(self.total_chars);
                self.selection = if na == nb && !self.selecting {
                    None
                } else {
                    Some((na, nb))
                };
            }
            break;
        }
    }

    pub fn measure_total_height(
        &mut self,
        frame: &mut Frame<'_>,
        width: f32,
        font_size: f32,
        palette: &Palette,
    ) -> f32 {
        let saved = self.last_area;
        let area = Rect::new(0.0, 0.0, width.max(160.0), saved.h.max(1.0));
        self.ensure_layout(frame, area, font_size, palette);
        if saved.w > 0.0 && saved.h > 1.0 && (saved.w - area.w).abs() < 0.5 {
            self.last_area = saved;
        }
        self.total_height.ceil()
    }

    /// Returns the 0-based index into rendered turns whose laid-out top is at
    /// or above `probe_y`, or `-1` when no turns are laid out yet.
    pub fn active_turn_index(&self, probe_y: f32) -> i64 {
        if self.turn_tops.is_empty() {
            return -1;
        }
        let idx = self.turn_tops.partition_point(|(_, top)| *top <= probe_y);
        idx.saturating_sub(1) as i64
    }

    /// Returns the laid-out document Y coordinate for the first item belonging
    /// to `turn_id`, or `-1.0` if `turn_id` is not present in the laid-out doc.
    pub fn turn_top_y(&self, turn_id: &str) -> f32 {
        self.turn_tops
            .iter()
            .find(|(id, _)| id == turn_id)
            .map(|(_, y)| *y)
            .unwrap_or(-1.0)
    }

    /// Returns the laid-out document rect of the user prompt bubble belonging
    /// to `turn_id` (falling back to the turn's first laid-out item rect when
    /// the turn has no user prompt bubble).
    pub fn turn_prompt_rect(&self, turn_id: &str) -> Option<Rect> {
        if turn_id.is_empty() {
            return None;
        }
        let mut fallback: Option<Rect> = None;
        for (idx, item) in self.doc.items.iter().enumerate() {
            if item.turn_id != turn_id {
                continue;
            }
            let Some(&item_top) = self.item_tops.get(idx) else {
                continue;
            };
            if let Some(entry) = self.cache.get(&item.id) {
                if let Some(local) = entry.prompt_bubble_rect {
                    return Some(Rect::new(
                        self.last_col_x + local.x,
                        item_top + local.y,
                        local.w,
                        local.h,
                    ));
                }
                if fallback.is_none() && entry.height > 0.0 {
                    fallback = Some(Rect::new(
                        self.last_col_x,
                        item_top,
                        self.last_col_w,
                        entry.height.min(56.0),
                    ));
                }
            }
        }
        fallback
    }

    // ========================================================================
    // Unified Search Across Every Conversation Item
    // ========================================================================

    fn update_search_matches(&mut self, spec: &MarkdownSearchSpec) {
        let key = ConvSearchCacheKey {
            doc_revision: self.doc_revision,
            layout_rev: self.layout_rev,
            query: spec.query.clone(),
            case_sensitive: spec.case_sensitive,
            whole_word: spec.whole_word,
            regex: spec.regex,
        };
        if self.search_cache_key.as_ref() == Some(&key) {
            return;
        }

        self.search_cache_key = Some(key);
        self.search_matches.clear();
        self.item_run_match_ranges.clear();
        self.item_block_match_ranges.clear();
        self.search_has_error = false;

        let item_count = self.doc.items.len();
        self.item_run_match_ranges.resize(item_count, 0..0);
        self.item_block_match_ranges
            .resize_with(item_count, Vec::new);

        if spec.query.is_empty() || item_count == 0 {
            return;
        }

        let matcher = match Matcher::new(
            &spec.query,
            SearchOptions {
                case_sensitive: spec.case_sensitive,
                whole_word: spec.whole_word,
                regex: spec.regex,
            },
        ) {
            Ok(m) => m,
            Err(_) => {
                self.search_has_error = true;
                return;
            }
        };

        for item_idx in 0..item_count {
            let item = &self.doc.items[item_idx];
            let Some(entry) = self.cache.get(&item.id) else {
                continue;
            };

            // 1. Matches inside `text_runs` (`entry.plain_text`)
            let run_start = self.search_matches.len();
            if !entry.plain_text.is_empty() && !entry.text_runs.is_empty() {
                let text = entry.plain_text.as_str();
                let mut byte_cursor = 0usize;
                let mut char_cursor = 0usize;
                let _ = matcher.find_all(text, |s, e| {
                    char_cursor += text[byte_cursor..s].chars().count();
                    let char_start = char_cursor;
                    char_cursor += text[s..e].chars().count();
                    let char_end = char_cursor;
                    byte_cursor = e;
                    self.search_matches.push(ConvSearchMatch {
                        item_idx,
                        block_idx: None,
                        char_start,
                        char_end,
                    });
                    ControlFlow::Continue(())
                });
            }
            self.item_run_match_ranges[item_idx] = run_start..self.search_matches.len();

            // 2. Matches inside Markdown `LaidBlock`s
            if !entry.blocks.is_empty() {
                let mut ranges = Vec::with_capacity(entry.blocks.len());
                for (bi, block) in entry.blocks.iter().enumerate() {
                    let b_start = self.search_matches.len();
                    let btext = block.text.as_ref();
                    if !btext.is_empty() {
                        let mut byte_cursor = 0usize;
                        let mut char_cursor = 0usize;
                        let _ = matcher.find_all(btext, |s, e| {
                            char_cursor += btext[byte_cursor..s].chars().count();
                            let char_start = char_cursor;
                            char_cursor += btext[s..e].chars().count();
                            let char_end = char_cursor;
                            byte_cursor = e;
                            self.search_matches.push(ConvSearchMatch {
                                item_idx,
                                block_idx: Some(bi),
                                char_start,
                                char_end,
                            });
                            ControlFlow::Continue(())
                        });
                    }
                    ranges.push(b_start..self.search_matches.len());
                }
                self.item_block_match_ranges[item_idx] = ranges;
            }
        }
    }

    pub fn search_match_count(&mut self, spec: &MarkdownSearchSpec) -> usize {
        self.update_search_matches(spec);
        self.search_matches.len()
    }

    pub fn cached_search_match_count(&self) -> usize {
        self.search_matches.len()
    }

    pub fn cached_search_has_error(&self) -> bool {
        self.search_has_error
    }

    /// Returns document-space rect `(x, y, w, h)` for `match_index`, scrolling wide
    /// tables/code blocks horizontally to reveal it when needed.
    pub fn search_match_rect(
        &mut self,
        spec: &MarkdownSearchSpec,
        match_index: usize,
    ) -> Option<Rect> {
        self.update_search_matches(spec);
        let found = *self.search_matches.get(match_index)?;
        let item = self.doc.items.get(found.item_idx)?;
        let entry = self.cache.get(&item.id)?;
        let item_top = *self.item_tops.get(found.item_idx)?;

        if let Some(bi) = found.block_idx {
            let block = entry.blocks.get(bi)?;
            let block_top = item_top + entry.md_y_offset + *entry.block_tops.get(bi)?;
            for (item_i, bitem) in block.items.iter().enumerate() {
                let Item::Text {
                    x,
                    baseline,
                    size,
                    span: Some(sp),
                    ..
                } = bitem
                else {
                    continue;
                };
                let sp_len = sp.advances.len();
                if found.char_end <= sp.start || found.char_start >= sp.start + sp_len {
                    continue;
                }
                let l0 = found.char_start.saturating_sub(sp.start);
                let l1 = (found.char_end - sp.start).min(sp_len);
                let x0 = *x + sp.advances[..l0].iter().sum::<f32>();
                let x1 = *x + sp.advances[..l1].iter().sum::<f32>();

                let item_u32 = item_i as u32;
                let mut dx = 0.0f32;
                if let Some((si, sc)) = block
                    .scrolls
                    .iter()
                    .enumerate()
                    .find(|(_, sc)| sc.items.contains(&item_u32))
                {
                    let max_sx = sc.max();
                    let mut sx = self
                        .hscroll
                        .get(&(found.item_idx, bi, si))
                        .copied()
                        .unwrap_or(0.0)
                        .clamp(0.0, max_sx);
                    let rel_x0 = x0 - sc.rect.x;
                    let rel_x1 = x1 - sc.rect.x;
                    let pad = 24.0f32;
                    if rel_x0 < sx + pad {
                        sx = (rel_x0 - pad).clamp(0.0, max_sx);
                    } else if rel_x1 > sx + sc.rect.w - pad {
                        sx = (rel_x1 - sc.rect.w + pad).clamp(0.0, max_sx);
                    }
                    self.hscroll.insert((found.item_idx, bi, si), sx);
                    dx = -sx;
                }

                let h = (*size * 1.4).max(16.0);
                let y = block_top + (*baseline - *size).max(0.0);
                return Some(Rect::new(
                    self.last_col_x + x0 + dx,
                    y,
                    (x1 - x0).max(4.0),
                    h,
                ));
            }
            return Some(Rect::new(
                self.last_col_x,
                block_top,
                4.0,
                block.height.clamp(16.0, 28.0),
            ));
        }

        // Match inside `text_runs`
        for run in &entry.text_runs {
            let run_len = run.advances.len();
            if found.char_end <= run.char_start || found.char_start >= run.char_start + run_len {
                continue;
            }
            let l0 = found.char_start.saturating_sub(run.char_start);
            let l1 = (found.char_end - run.char_start).min(run_len);
            let x0 = run.x + run.advances[..l0].iter().sum::<f32>();
            let x1 = run.x + run.advances[..l1].iter().sum::<f32>();
            let h = (run.size * 1.4).max(16.0);
            let y = item_top + (run.baseline - run.size).max(0.0);
            return Some(Rect::new(self.last_col_x + x0, y, (x1 - x0).max(4.0), h));
        }
        Some(Rect::new(
            self.last_col_x,
            item_top,
            4.0,
            entry.height.clamp(16.0, 28.0),
        ))
    }

    // ========================================================================
    // Viewport-Virtualized O(log N + visible) Rendering
    // ========================================================================

    pub fn render(
        &mut self,
        frame: &mut Frame<'_>,
        area: Rect,
        font_size: f32,
        palette: &Palette,
        mouse: Option<(f32, f32)>,
        search: &MarkdownSearchSpec,
    ) {
        let conv_pal = ConvPalette::for_theme(palette.dark, self.doc.custom_bg_rgb);
        frame.rect(area, conv_pal.canvas_bg);
        self.ensure_layout(frame, area, font_size, palette);
        self.update_search_matches(search);

        self.frame_md_links.clear();
        self.frame_code_copy = None;

        if self.doc.items.is_empty() {
            return;
        }

        let col_x = self.last_col_x;
        let scroll_y = self.scroll_y;
        let scale = frame.scale();
        let view_top = scroll_y;
        let view_bottom = scroll_y + area.h;

        let selection = self
            .selection
            .map(|(a, b)| if a <= b { (a, b) } else { (b, a) });
        let active_match = search.active_match;

        // Binary search the first item whose bottom could intersect `view_top - 48`.
        let first_idx = {
            let mut idx = self
                .item_tops
                .partition_point(|&top| top <= view_top - 48.0);
            while idx > 0 {
                let prev = idx - 1;
                if self.item_tops[prev] + self.item_heights[prev] >= view_top - 48.0 {
                    idx = prev;
                } else {
                    break;
                }
            }
            idx
        };

        let mut visible_md_indices = Vec::new();
        let mut hovered_code_btn: Option<(Rect, Arc<str>)> = None;

        frame.within(area, |frame| {
            for item_idx in first_idx..self.doc.items.len() {
                let item_top = self.item_tops[item_idx];
                let item_h = self.item_heights[item_idx];
                if item_top > view_bottom + 48.0 {
                    break;
                }
                if item_top + item_h < view_top - 48.0 {
                    continue;
                }

                let item_id = &self.doc.items[item_idx].id;
                let Some(entry) = self.cache.get(item_id) else {
                    continue;
                };
                let item_y = area.y + item_top - scroll_y;
                let item_char_start = self.item_char_starts[item_idx];

                // 1. Paint chrome ops (bubbles, cards, borders, hover backgrounds, icons, thumbnails).
                for op in &entry.chrome {
                    match op {
                        ConvDrawOp::Rect { rect, color } => {
                            let r = Rect::new(col_x + rect.x, item_y + rect.y, rect.w, rect.h)
                                .intersect(area);
                            if r.w > 0.0 && r.h > 0.0 {
                                frame.rect(r, *color);
                            }
                        }
                        ConvDrawOp::Rounded {
                            rect,
                            color,
                            radius,
                        } => {
                            let r = Rect::new(col_x + rect.x, item_y + rect.y, rect.w, rect.h);
                            frame.rect_clipped(r, *color, *radius, area);
                        }
                        ConvDrawOp::RoundedCorners { rect, color, radii } => {
                            let r = Rect::new(col_x + rect.x, item_y + rect.y, rect.w, rect.h);
                            frame.rect_corners(r, *color, *radii, area);
                        }
                        ConvDrawOp::RoundedBorder {
                            rect,
                            color,
                            radius,
                            width,
                        } => {
                            let strokes = rounded_outline_strokes(
                                col_x + rect.x + 0.5,
                                item_y + rect.y + 0.5,
                                (rect.w - 1.0).max(0.0),
                                (rect.h - 1.0).max(0.0),
                                (*radius - 0.5).max(0.0),
                            );
                            frame.stroke(&strokes, *width, *color, area);
                        }
                        ConvDrawOp::HoverFill {
                            hit_rect,
                            draw_rect,
                            color,
                            radii,
                        } => {
                            let hr = Rect::new(
                                col_x + hit_rect.x,
                                item_y + hit_rect.y,
                                hit_rect.w,
                                hit_rect.h,
                            );
                            if mouse.is_some_and(|(mx, my)| hr.contains(mx, my)) {
                                let dr = Rect::new(
                                    col_x + draw_rect.x,
                                    item_y + draw_rect.y,
                                    draw_rect.w,
                                    draw_rect.h,
                                );
                                if radii.iter().any(|&r| r > 0.0) {
                                    frame.rect_corners(dr, *color, *radii, area);
                                } else {
                                    frame.rect(dr.intersect(area), *color);
                                }
                            }
                        }
                        ConvDrawOp::StrokeIcon {
                            strokes,
                            width,
                            color,
                            hover_rect,
                            hover_color,
                            only_on_hover_rect,
                        } => {
                            if let Some(gate) = only_on_hover_rect {
                                let gr = Rect::new(
                                    col_x + gate.x,
                                    item_y + gate.y,
                                    gate.w,
                                    gate.h,
                                );
                                if !mouse.is_some_and(|(mx, my)| gr.contains(mx, my)) {
                                    continue;
                                }
                            }
                            let c = if let (Some(hr), Some(hc)) = (hover_rect, hover_color) {
                                let sr =
                                    Rect::new(col_x + hr.x, item_y + hr.y, hr.w, hr.h);
                                if mouse.is_some_and(|(mx, my)| sr.contains(mx, my)) {
                                    *hc
                                } else {
                                    *color
                                }
                            } else {
                                *color
                            };
                            let shifted: Vec<Stroke> = strokes
                                .iter()
                                .map(|st| shift_stroke(*st, col_x, item_y))
                                .collect();
                            frame.stroke(&shifted, *width, c, area);
                        }
                        ConvDrawOp::CircleFill { cx, cy, r, color } => {
                            let rect = Rect::new(
                                col_x + cx - r,
                                item_y + cy - r,
                                r * 2.0,
                                r * 2.0,
                            );
                            frame.rect_clipped(rect, *color, *r, area);
                        }
                        ConvDrawOp::Spinner { cx, cy, r, color } => {
                            let sx = col_x + cx;
                            let sy = item_y + cy;
                            // Subtle track ring
                            frame.stroke(
                                &[Stroke::Circle(sx, sy, *r)],
                                1.5,
                                color.alpha(0.22),
                                area,
                            );
                            let start = self.spinner_phase;
                            let end = start + PI * 1.15;
                            frame.stroke(
                                &[Stroke::Arc(sx, sy, *r, start, end)],
                                1.5,
                                *color,
                                area,
                            );
                        }
                        ConvDrawOp::ImageThumb {
                            rect,
                            path,
                            ordinal,
                        } => {
                            let r = Rect::new(col_x + rect.x, item_y + rect.y, rect.w, rect.h);
                            frame.rect_clipped(r, conv_pal.card_bg, 8.0, area);
                            let pw = (r.w * scale).round().max(1.0) as u32;
                            let ph = (r.h * scale).round().max(1.0) as u32;
                            if let Some(ImageSlot::Ready {
                                picture, pixels, ..
                            }) = self.images.get_mut(path)
                            {
                                let cached = pixels
                                    .iter()
                                    .find(|p| p.width == pw && p.height == ph)
                                    .cloned()
                                    .or_else(|| {
                                        let pic = picture.as_ref()?;
                                        let rendered = Arc::new(pic.render(pw, ph));
                                        if pixels.len() >= 2 {
                                            pixels.pop();
                                        }
                                        pixels.insert(0, rendered.clone());
                                        Some(rendered)
                                    });
                                if let Some(px) = cached {
                                    let inner = r.inset(1.0, 1.0);
                                    frame.pixels_scaled(
                                        inner,
                                        px.width,
                                        px.height,
                                        &px.rgba,
                                        inner.intersect(area),
                                    );
                                }
                            }
                            let border_strokes = rounded_outline_strokes(
                                r.x + 0.5,
                                r.y + 0.5,
                                (r.w - 1.0).max(0.0),
                                (r.h - 1.0).max(0.0),
                                7.5,
                            );
                            frame.stroke(&border_strokes, 1.0, conv_pal.border, area);

                            // `#ordinal` badge at bottom-right
                            let badge = format!("#{ordinal}");
                            let bw = frame.measure(FontKind::Mono, 9.5, &badge) + 10.0;
                            let bh = 16.0;
                            let br = Rect::new(r.right() - bw - 5.0, r.bottom() - bh - 5.0, bw, bh);
                            frame.rect_clipped(br, Color::hex(0x000000).alpha(0.66), bh * 0.5, area);
                            let m = frame.metrics(FontKind::Mono, 9.5);
                            let tx = br.x + (br.w - (bw - 10.0)) * 0.5;
                            let ty = br.y + (br.h + m.ascent - m.descent) * 0.5;
                            frame.text_faux(
                                FontKind::Mono,
                                FAUX_BOLD,
                                9.5,
                                tx,
                                ty,
                                &badge,
                                Color::hex(0xFFFFFF),
                                area,
                            );
                        }
                        ConvDrawOp::UiLabel {
                            x,
                            baseline,
                            font,
                            faux,
                            size,
                            text,
                            color,
                            hover_rect,
                            hover_color,
                            only_on_hover_rect,
                            clip,
                        } => {
                            if let Some(gate) = only_on_hover_rect {
                                let gr = Rect::new(
                                    col_x + gate.x,
                                    item_y + gate.y,
                                    gate.w,
                                    gate.h,
                                );
                                if !mouse.is_some_and(|(mx, my)| gr.contains(mx, my)) {
                                    continue;
                                }
                            }
                            let c = if let (Some(hr), Some(hc)) = (hover_rect, hover_color) {
                                let sr =
                                    Rect::new(col_x + hr.x, item_y + hr.y, hr.w, hr.h);
                                if mouse.is_some_and(|(mx, my)| sr.contains(mx, my)) {
                                    *hc
                                } else {
                                    *color
                                }
                            } else {
                                *color
                            };
                            let label_clip = clip
                                .map(|cr| {
                                    Rect::new(col_x + cr.x, item_y + cr.y, cr.w, cr.h)
                                        .intersect(area)
                                })
                                .unwrap_or(area);
                            if label_clip.w > 0.0 && label_clip.h > 0.0 {
                                frame.text_faux(
                                    *font,
                                    *faux,
                                    *size,
                                    col_x + *x,
                                    item_y + *baseline,
                                    text,
                                    c,
                                    label_clip,
                                );
                            }
                        }
                    }
                }

                // Re-borrow `entry` immutably after any image-slot mutation above.
                let Some(entry) = self.cache.get(item_id) else {
                    continue;
                };

                // 2. Paint selectable `text_runs` with unified selection + search highlights.
                let run_match_range = self
                    .item_run_match_ranges
                    .get(item_idx)
                    .cloned()
                    .unwrap_or(0..0);
                for run in &entry.text_runs {
                    let sx = col_x + run.x;
                    let sy = item_y + run.baseline;
                    let metrics = frame.metrics(run.font, run.size);
                    if sy + metrics.descent < area.y - 8.0 || sy - metrics.ascent > area.bottom() + 8.0 {
                        continue;
                    }
                    let run_clip = run
                        .clip
                        .map(|cr| {
                            Rect::new(col_x + cr.x, item_y + cr.y, cr.w, cr.h).intersect(area)
                        })
                        .unwrap_or(area);
                    if run_clip.w <= 0.0 || run_clip.h <= 0.0 {
                        continue;
                    }

                    let run_len = run.advances.len();
                    let global_c0 = item_char_start + run.char_start;
                    let global_c1 = global_c0 + run_len;

                    // Selection highlight
                    if let Some((sel0, sel1)) = selection
                        && sel1 > global_c0
                        && sel0 < global_c1
                    {
                        let l0 = sel0.saturating_sub(global_c0);
                        let l1 = (sel1 - global_c0).min(run_len);
                        let x0 = sx + run.advances[..l0].iter().sum::<f32>();
                        let x1 = sx + run.advances[..l1].iter().sum::<f32>();
                        let hr = Rect::new(
                            x0,
                            sy - metrics.ascent,
                            (x1 - x0).max(2.0),
                            metrics.ascent + metrics.descent,
                        )
                        .intersect(run_clip);
                        if hr.w > 0.0 && hr.h > 0.0 {
                            frame.rect(hr, palette.selection);
                        }
                    }

                    // Search highlight
                    for global_idx in run_match_range.clone() {
                        let found = self.search_matches[global_idx];
                        if found.char_end > run.char_start
                            && found.char_start < run.char_start + run_len
                        {
                            let l0 = found.char_start.saturating_sub(run.char_start);
                            let l1 = (found.char_end - run.char_start).min(run_len);
                            let x0 = sx + run.advances[..l0].iter().sum::<f32>();
                            let x1 = sx + run.advances[..l1].iter().sum::<f32>();
                            let hr = Rect::new(
                                x0,
                                sy - metrics.ascent,
                                (x1 - x0).max(2.0),
                                metrics.ascent + metrics.descent,
                            );
                            draw_search_highlight(
                                frame,
                                hr,
                                active_match == Some(global_idx),
                                run_clip,
                                palette,
                            );
                        }
                    }

                    let text_color = if let (Some(hr), Some(hc)) = (run.hover_rect, run.hover_color)
                    {
                        let sr = Rect::new(col_x + hr.x, item_y + hr.y, hr.w, hr.h);
                        if mouse.is_some_and(|(mx, my)| sr.contains(mx, my)) {
                            hc
                        } else {
                            run.color
                        }
                    } else {
                        run.color
                    };

                    frame.text_faux(
                        run.font,
                        run.faux,
                        run.size,
                        sx,
                        sy,
                        &run.text,
                        text_color,
                        run_clip,
                    );

                    if run.strikethrough {
                        let total_w: f32 = run.advances.iter().sum();
                        let line_y = sy - metrics.ascent * 0.32;
                        let sr = Rect::new(sx, line_y, total_w, 1.0).intersect(run_clip);
                        if sr.w > 0.0 && sr.h > 0.0 {
                            frame.rect(sr, run.strike_color);
                        }
                    }
                }

                // 3. Paint Winc Markdown `LaidBlock`s for AssistantMarkdown items.
                if !entry.blocks.is_empty() {
                    let col_clip = Rect::new(col_x - 2.0, area.y, self.last_col_w + 4.0, area.h).intersect(area);
        let md_origin_y = item_top + entry.md_y_offset;
                    let block_count = entry.blocks.len();
                    for bi in 0..block_count {
                        let entry = self.cache.get(item_id).expect("cached item");
                        let b_top = md_origin_y + entry.block_tops[bi];
                        let b_h = entry.blocks[bi].height;
                        if b_top + b_h < view_top - 40.0 || b_top > view_bottom + 40.0 {
                            continue;
                        }
                        let base_y = area.y + b_top - scroll_y;
                        let block_global_char_start = item_char_start + entry.block_char_starts[bi];

                        visible_md_indices.clear();
                        entry.blocks[bi].visible(
                            (view_top - b_top).max(0.0) - 40.0,
                            (view_bottom - b_top) + 40.0,
                            &mut visible_md_indices,
                        );

                        let scroll_count = entry.blocks[bi].scrolls.len();
                        let mut scroller_offsets: Vec<(Rect, f32, f32, Range<u32>)> =
                            Vec::with_capacity(scroll_count);
                        for (si, sc) in entry.blocks[bi].scrolls.iter().enumerate() {
                            let max_sx = sc.max();
                            let sx = self
                                .hscroll
                                .get(&(item_idx, bi, si))
                                .copied()
                                .unwrap_or(0.0)
                                .clamp(0.0, max_sx);
                            let screen_rect = Rect::new(
                                col_x + sc.rect.x,
                                base_y + sc.rect.y,
                                sc.rect.w,
                                sc.rect.h,
                            );
                            scroller_offsets.push((screen_rect, sx, max_sx, sc.items.clone()));
                        }

                        let block_match_range = self
                            .item_block_match_ranges
                            .get(item_idx)
                            .and_then(|v| v.get(bi))
                            .cloned()
                            .unwrap_or(0..0);

                        for &bitem_idx_u32 in &visible_md_indices {
                            let bitem_idx = bitem_idx_u32 as usize;
                            let (dx, item_clip) = scroller_offsets
                                .iter()
                                .find(|(_, _, _, range)| range.contains(&bitem_idx_u32))
                                .map(|(r, sx, _, _)| (-*sx, r.intersect(col_clip)))
                                .unwrap_or((0.0, col_clip));

                            if item_clip.w <= 0.0 || item_clip.h <= 0.0 {
                                continue;
                            }

                            let entry = self.cache.get(item_id).expect("cached item");
                            match &entry.blocks[bi].items[bitem_idx] {
                                Item::Fill {
                                    rect,
                                    color,
                                    radius,
                                } => {
                                    let r = Rect::new(
                                        col_x + rect.x + dx,
                                        base_y + rect.y,
                                        rect.w,
                                        rect.h,
                                    );
                                    if *radius > 0.0 {
                                        frame.rect_clipped(r, *color, *radius, item_clip);
                                    } else {
                                        frame.rect(r.intersect(item_clip), *color);
                                    }
                                }
                                Item::Corners {
                                    rect,
                                    color,
                                    radii,
                                } => {
                                    let r = Rect::new(
                                        col_x + rect.x + dx,
                                        base_y + rect.y,
                                        rect.w,
                                        rect.h,
                                    );
                                    frame.rect_corners(r, *color, *radii, item_clip);
                                }
                                Item::Text {
                                    x,
                                    baseline,
                                    text,
                                    font,
                                    faux,
                                    size,
                                    color,
                                    span,
                                } => {
                                    let sx = col_x + *x + dx;
                                    let sy = base_y + *baseline;
                                    let metrics = frame.metrics(*font, *size);

                                    if let Some(sp) = span {
                                        let sp_len = sp.advances.len();
                                        let item_c0 = block_global_char_start + sp.start;
                                        let item_c1 = item_c0 + sp_len;
                                        if let Some((sel0, sel1)) = selection
                                            && sel1 > item_c0
                                            && sel0 < item_c1
                                        {
                                            let l0 = sel0.saturating_sub(item_c0);
                                            let l1 = (sel1 - item_c0).min(sp_len);
                                            let x0 = sx + sp.advances[..l0].iter().sum::<f32>();
                                            let x1 = sx + sp.advances[..l1].iter().sum::<f32>();
                                            let hr = Rect::new(
                                                x0,
                                                sy - metrics.ascent,
                                                (x1 - x0).max(2.0),
                                                metrics.ascent + metrics.descent,
                                            )
                                            .intersect(item_clip);
                                            if hr.w > 0.0 && hr.h > 0.0 {
                                                frame.rect(hr, palette.selection);
                                            }
                                        }
                                        for global_idx in block_match_range.clone() {
                                            let found = self.search_matches[global_idx];
                                            if found.char_end > sp.start
                                                && found.char_start < sp.start + sp_len
                                            {
                                                let l0 = found.char_start.saturating_sub(sp.start);
                                                let l1 = (found.char_end - sp.start).min(sp_len);
                                                let x0 = sx
                                                    + measure_prefix(
                                                        frame, *font, *faux, *size, text, l0,
                                                    );
                                                let x1 = sx
                                                    + measure_prefix(
                                                        frame, *font, *faux, *size, text, l1,
                                                    );
                                                let hr = Rect::new(
                                                    x0,
                                                    sy - metrics.ascent,
                                                    (x1 - x0).max(2.0),
                                                    metrics.ascent + metrics.descent,
                                                );
                                                draw_search_highlight(
                                                    frame,
                                                    hr,
                                                    active_match == Some(global_idx),
                                                    item_clip,
                                                    palette,
                                                );
                                            }
                                        }
                                    }

                                    frame.text_faux(
                                        *font, *faux, *size, sx, sy, text, *color, item_clip,
                                    );
                                }
                                Item::Image { rect, path, .. } => {
                                    let r = Rect::new(
                                        col_x + rect.x + dx,
                                        base_y + rect.y,
                                        rect.w,
                                        rect.h,
                                    );
                                    let pw = (r.w * scale).round().max(1.0) as u32;
                                    let ph = (r.h * scale).round().max(1.0) as u32;
                                    let path_owned = path.clone();
                                    if let Some(ImageSlot::Ready {
                                        picture, pixels, ..
                                    }) = self.images.get_mut(&path_owned)
                                    {
                                        let cached = pixels
                                            .iter()
                                            .find(|p| p.width == pw && p.height == ph)
                                            .cloned()
                                            .or_else(|| {
                                                let pic = picture.as_ref()?;
                                                let rendered = Arc::new(pic.render(pw, ph));
                                                if pixels.len() >= 4 {
                                                    pixels.pop();
                                                }
                                                pixels.insert(0, rendered.clone());
                                                Some(rendered)
                                            });
                                        if let Some(px) = cached {
                                            frame.pixels_scaled(
                                                r,
                                                px.width,
                                                px.height,
                                                &px.rgba,
                                                item_clip,
                                            );
                                        }
                                    }
                                }
                                Item::Path {
                                    strokes,
                                    width,
                                    color,
                                    ..
                                } => {
                                    let shifted: Vec<Stroke> = strokes
                                        .iter()
                                        .map(|st| shift_stroke(*st, col_x + dx, base_y))
                                        .collect();
                                    frame.stroke(&shifted, *width, *color, item_clip);
                                }
                                Item::Polygon { points, color, .. } => {
                                    let shifted: Vec<(f32, f32)> = points
                                        .iter()
                                        .map(|&(px, py)| (col_x + dx + px, base_y + py))
                                        .collect();
                                    frame.polygon(&shifted, *color, item_clip);
                                }
                                Item::Link { rect, url } => {
                                    let r = Rect::new(
                                        col_x + rect.x + dx,
                                        base_y + rect.y,
                                        rect.w,
                                        rect.h,
                                    )
                                    .intersect(item_clip);
                                    if r.w > 0.0 && r.h > 0.0 {
                                        self.frame_md_links.push((r, item_idx, url.clone()));
                                    }
                                }
                                Item::Code { rect, text, .. } => {
                                    let r = Rect::new(
                                        col_x + rect.x + dx,
                                        base_y + rect.y,
                                        rect.w,
                                        rect.h,
                                    );
                                    if let Some((mx, my)) = mouse
                                        && r.contains(mx, my)
                                    {
                                        let btn_w = 48.0;
                                        let btn_h = 22.0;
                                        let btn = Rect::new(
                                            r.right() - btn_w - 8.0,
                                            (r.y + 8.0)
                                                .max(area.y + 6.0)
                                                .min(r.bottom() - btn_h - 6.0),
                                            btn_w,
                                            btn_h,
                                        );
                                        if btn.y >= r.y && btn.bottom() <= r.bottom() {
                                            hovered_code_btn = Some((btn, text.clone()));
                                        }
                                    }
                                }
                                Item::Check { .. } | Item::Spot { .. } | Item::Table { .. } => {}
                            }
                        }

                        // Horizontal scrollbars under wide tables / code blocks
                        for (screen_rect, sx, max_sx, _) in &scroller_offsets {
                            if *max_sx <= 1.0 {
                                continue;
                            }
                            let bar_y = screen_rect.bottom() - SCROLL_BAR_ROOM + 3.0;
                            let track_w = screen_rect.w;
                            let thumb_w =
                                ((track_w / (track_w + *max_sx)) * track_w).clamp(24.0, track_w);
                            let thumb_x = screen_rect.x + (*sx / *max_sx) * (track_w - thumb_w);
                            frame.rounded(
                                Rect::new(thumb_x, bar_y, thumb_w, 4.0),
                                palette.scrollbar_thumb,
                                2.0,
                            );
                        }
                    }
                }
            }

            // Hovered code block Copy pill button
            if let Some((btn, code_text)) = hovered_code_btn {
                let hovered = mouse.is_some_and(|(mx, my)| btn.contains(mx, my));
                let bg = if hovered {
                    palette.accent_fill
                } else {
                    palette.popup_bg
                };
                let fg = if hovered {
                    Color::hex(0xFFFFFF)
                } else {
                    palette.text_muted
                };
                frame.rounded(btn, bg, 5.0);
                let label = "Copy";
                let label_w = frame.measure(FontKind::Ui, 11.0, label);
                let m = frame.metrics(FontKind::Ui, 11.0);
                let tx = btn.x + (btn.w - label_w) * 0.5;
                let ty = btn.y + (btn.h + m.ascent - m.descent) * 0.5;
                frame.text(FontKind::Ui, 11.0, tx, ty, label, fg, area);
                self.frame_code_copy = Some((btn, code_text));
            }

            // Subtle right-edge search match ticks (when search is active)
            if !self.search_matches.is_empty() && area.h > 24.0 && self.total_height > 1.0 {
                let denom = self.total_height;
                let tick_x = area.right() - 10.0;
                let mut last_bucket = i32::MIN;
                for (idx, found) in self.search_matches.iter().enumerate() {
                    if active_match == Some(idx) {
                        continue;
                    }
                    let Some(&top) = self.item_tops.get(found.item_idx) else {
                        continue;
                    };
                    let y = area.y + ((top / denom) * (area.h - 4.0)).clamp(2.0, area.h - 4.0);
                    let bucket = (y * 0.5).round() as i32;
                    if bucket != last_bucket {
                        last_bucket = bucket;
                        frame.rounded(
                            Rect::new(tick_x, y, 5.0, 2.0),
                            palette.search_current_border.alpha(0.45),
                            1.0,
                        );
                    }
                }
                if let Some(active_idx) = active_match
                    && let Some(found) = self.search_matches.get(active_idx)
                    && let Some(&top) = self.item_tops.get(found.item_idx)
                {
                    let y = area.y + ((top / denom) * (area.h - 5.0)).clamp(2.0, area.h - 5.0);
                    frame.rounded(
                        Rect::new(tick_x - 1.0, y, 7.0, 3.0),
                        palette.search_current_border,
                        1.5,
                    );
                }
            }
        });
    }

    // ========================================================================
    // Pointer, Click-vs-Drag Selection, Context Menu, & Horizontal Scroll
    // ========================================================================

    pub fn hscroll_only(&mut self, dx: f32, mouse: Option<(f32, f32)>) -> bool {
        if dx.abs() <= 0.1 {
            return false;
        }
        let Some((mx, my)) = mouse else {
            return false;
        };
        let doc_y = (my - self.last_area.y) + self.scroll_y;
        let idx = self.item_index_near_y(doc_y);
        let lo = idx.saturating_sub(1);
        let hi = (idx + 2).min(self.doc.items.len());
        for item_idx in lo..hi {
            let item = &self.doc.items[item_idx];
            let Some(entry) = self.cache.get(&item.id) else {
                continue;
            };
            if entry.blocks.is_empty() {
                continue;
            }
            let item_top = self.item_tops[item_idx];
            for (bi, block) in entry.blocks.iter().enumerate() {
                let base_y =
                    self.last_area.y + item_top + entry.md_y_offset + entry.block_tops[bi]
                        - self.scroll_y;
                for (si, sc) in block.scrolls.iter().enumerate() {
                    let max_sx = sc.max();
                    if max_sx <= 1.0 {
                        continue;
                    }
                    let screen_r = Rect::new(
                        self.last_col_x + sc.rect.x,
                        base_y + sc.rect.y,
                        sc.rect.w,
                        sc.rect.h,
                    );
                    if screen_r.contains(mx, my) {
                        let slot = self.hscroll.entry((item_idx, bi, si)).or_insert(0.0);
                        *slot = (*slot + dx).clamp(0.0, max_sx);
                        return true;
                    }
                }
            }
        }
        false
    }

    pub fn cursor_at(&self, x: f32, y: f32) -> WincCursorKind {
        if let Some((btn, _)) = &self.frame_code_copy
            && btn.contains(x, y)
        {
            return WincCursorKind::PointingHand;
        }
        for (r, _, _) in self.frame_md_links.iter().rev() {
            if r.contains(x, y) {
                return WincCursorKind::PointingHand;
            }
        }
        if self.hit_box_at(x, y).is_some() {
            return WincCursorKind::PointingHand;
        }
        if self.hit_char_pos(x, y, false).is_some() {
            return WincCursorKind::IBeam;
        }
        WincCursorKind::Arrow
    }

    pub fn mouse_down(
        &mut self,
        x: f32,
        y: f32,
        shift: bool,
        click_count: u32,
    ) -> Option<PendingAction> {
        self.mouse_down_pos = Some((x, y));
        self.pending_click = None;
        self.drag_anchor = None;

        // 1. Immediate non-selectable floating code copy pill
        if let Some((btn, code_text)) = self.frame_code_copy.clone()
            && btn.contains(x, y)
        {
            self.pending_click = Some(PendingClick::CodeCopy { text: code_text });
            self.selecting = false;
            return None;
        }

        // 2. Multi-click (double-click word / triple-click paragraph) always selects immediately
        if click_count >= 2
            && let Some(pos) = self.hit_char_pos(x, y, false)
        {
            let (s, e) = if click_count >= 3 {
                self.block_bounds_at(pos)
            } else {
                self.word_bounds_at(pos)
            };
            self.selection = Some((s, e));
            self.selecting = false;
            return None;
        }

        // 3. Shift-click extends existing selection immediately
        if shift
            && let Some((anchor, _)) = self.selection
            && let Some(pos) = self.hit_char_pos(x, y, true)
        {
            self.selection = Some((anchor, pos));
            self.selecting = true;
            return None;
        }

        // 4. Interactive Markdown links (click opens link or toggles <details>,
        //    drag > 3.5pt selects text). Check regular links before full-row
        //    <details> disclosure hits so inline links inside <summary> take priority.
        if let Some((_, item_idx, url)) = self
            .frame_md_links
            .iter()
            .rev()
            .find(|(r, _, url)| !url.starts_with(DETAILS) && r.contains(x, y))
            .or_else(|| {
                self.frame_md_links
                    .iter()
                    .rev()
                    .find(|(r, _, _)| r.contains(x, y))
            })
        {
            let item_id = self
                .doc
                .items
                .get(*item_idx)
                .map(|item| item.id.clone())
                .unwrap_or_default();
            self.pending_click = Some(PendingClick::MdLink {
                item_id,
                url: url.clone(),
            });
            self.drag_anchor = self.hit_char_pos(x, y, true);
            self.selecting = false;
            return None;
        }

        // 5. Item hit boxes (tool groups, buttons, diff rows, thumbnails)
        if let Some(hit) = self.hit_box_at(x, y) {
            let allows_drag = hit.allows_drag_select;
            self.pending_click = Some(PendingClick::Hit(hit.action));
            if allows_drag {
                self.drag_anchor = self.hit_char_pos(x, y, true);
            }
            self.selecting = false;
            return None;
        }

        // 6. Plain text selection start
        if let Some(pos) = self.hit_char_pos(x, y, true) {
            self.selection = Some((pos, pos));
            self.drag_anchor = Some(pos);
            self.selecting = true;
        } else {
            self.selection = None;
            self.selecting = false;
        }
        None
    }

    pub fn mouse_drag(&mut self, x: f32, y: f32) {
        if !self.selecting
            && let Some((dx0, dy0)) = self.mouse_down_pos
        {
            let dist = ((x - dx0).powi(2) + (y - dy0).powi(2)).sqrt();
            if dist > DRAG_THRESHOLD {
                // Transition smoothly from pending click into continuous text selection!
                if let Some(anchor) = self.drag_anchor.or_else(|| self.hit_char_pos(dx0, dy0, true))
                {
                    self.pending_click = None;
                    self.selecting = true;
                    self.selection = Some((anchor, anchor));
                } else {
                    self.pending_click = None;
                }
            }
        }
        if !self.selecting {
            return;
        }
        if let Some(pos) = self.hit_char_pos(x, y, true)
            && let Some((anchor, _)) = self.selection
        {
            self.selection = Some((anchor, pos));
        }
    }

    pub fn mouse_up(&mut self) -> Option<PendingAction> {
        self.selecting = false;
        self.mouse_down_pos = None;
        self.drag_anchor = None;

        if let Some((a, b)) = self.selection
            && a == b
        {
            self.selection = None;
        }

        let click = self.pending_click.take()?;
        match click {
            PendingClick::CodeCopy { text } => Some(PendingAction {
                kind: WincActionKind::CopiedText,
                payload: text.to_string(),
            }),
            PendingClick::MdLink { item_id, url } => {
                if let Some(id_str) = url.strip_prefix(DETAILS) {
                    if let Ok(id) = u64::from_str_radix(id_str, 16)
                        && !item_id.is_empty()
                    {
                        let remove_key = {
                            let set = self.toggled_details.entry(item_id.clone()).or_default();
                            if !set.remove(&id) {
                                set.insert(id);
                            }
                            set.is_empty()
                        };
                        if remove_key {
                            self.toggled_details.remove(&item_id);
                        }
                    }
                    return None;
                }
                if url.starts_with("http://")
                    || url.starts_with("https://")
                    || url.starts_with("mailto:")
                {
                    return Some(PendingAction {
                        kind: WincActionKind::OpenUrl,
                        payload: url.to_string(),
                    });
                }
                let stripped = url.strip_prefix("file://").unwrap_or(&url);
                let clean = stripped.split('#').next().unwrap_or(stripped);
                let decoded = percent_decode(clean);
                let path = PathBuf::from(&decoded);
                let resolved = if path.is_absolute() {
                    path
                } else if let Some(ref base) = self.doc.base_dir {
                    base.join(path)
                } else {
                    path
                };
                Some(PendingAction {
                    kind: WincActionKind::OpenFile,
                    payload: resolved.to_string_lossy().into_owned(),
                })
            }
            PendingClick::Hit(action) => Some(action_to_pending(action)),
        }
    }

    /// Returns a tab-separated context descriptor for right-click menus at `(x, y)`.
    pub fn hit_context(&self, x: f32, y: f32) -> Option<String> {
        // Check real Markdown links under pointer first (skip internal <details> toggle links).
        for (r, _, url) in self.frame_md_links.iter().rev() {
            if !url.starts_with(DETAILS) && r.contains(x, y) {
                return Some(format!("link\t{}", url));
            }
        }
        // Check hovered code block
        if let Some((_, ref code)) = self.frame_code_copy {
            // Find if pointer is inside the code block item
            let doc_y = (y - self.last_area.y) + self.scroll_y;
            let idx = self.item_index_near_y(doc_y);
            if let Some(item) = self.doc.items.get(idx) {
                return Some(format!(
                    "code_block\t{}\t{}\t{}",
                    item.turn_id,
                    item.id,
                    code.len()
                ));
            }
        }

        let doc_y = (y - self.last_area.y) + self.scroll_y;
        let idx = self.item_index_near_y(doc_y);
        let lo = idx.saturating_sub(1);
        let hi = (idx + 2).min(self.doc.items.len());
        for item_idx in lo..hi {
            let item = &self.doc.items[item_idx];
            let Some(entry) = self.cache.get(&item.id) else {
                continue;
            };
            let lx = x - self.last_col_x;
            let ly = doc_y - self.item_tops[item_idx];
            if ly < -4.0 || ly > entry.height + 4.0 {
                continue;
            }
            // Specific sub-regions are pushed after enclosing item regions, so iterate in reverse.
            for ctx in entry.contexts.iter().rev() {
                if ctx.rect.contains(lx, ly) {
                    return Some(ctx.descriptor.clone());
                }
            }
        }
        None
    }

    /// Returns code text if the pointer is currently over a fenced Markdown code block.
    pub fn hovered_code_text(&self) -> Option<String> {
        self.frame_code_copy.as_ref().map(|(_, t)| t.to_string())
    }

    pub fn selected_text(&self) -> Option<String> {
        let (a, b) = self.selection?;
        let (s, e) = if a <= b { (a, b) } else { (b, a) };
        if s == e {
            return None;
        }
        let mut out = String::new();
        for (item_idx, item) in self.doc.items.iter().enumerate() {
            let Some(entry) = self.cache.get(&item.id) else {
                continue;
            };
            let i0 = self.item_char_starts[item_idx];
            let i1 = i0 + entry.char_count;
            if e <= i0 || s >= i1 + 1 {
                continue;
            }
            let local_s = s.saturating_sub(i0);
            let local_e = e.saturating_sub(i0).min(entry.char_count);
            if local_s >= local_e {
                continue;
            }
            if !entry.blocks.is_empty() {
                for (bi, block) in entry.blocks.iter().enumerate() {
                    let b0 = entry.block_char_starts[bi];
                    let b1 = b0 + block.chars;
                    if local_e <= b0 || local_s >= b1 + 1 {
                        continue;
                    }
                    let bs = local_s.saturating_sub(b0);
                    let be = local_e.saturating_sub(b0).min(block.chars);
                    if bs >= be {
                        continue;
                    }
                    if !out.is_empty() {
                        out.push('\n');
                    }
                    for ch in block.text.chars().skip(bs).take(be - bs) {
                        out.push(ch);
                    }
                }
            } else if !entry.plain_text.is_empty() {
                if !out.is_empty() {
                    out.push('\n');
                }
                for ch in entry
                    .plain_text
                    .chars()
                    .skip(local_s)
                    .take(local_e - local_s)
                {
                    out.push(ch);
                }
            }
        }
        (!out.is_empty()).then_some(out)
    }

    pub fn copy_all_text(&self, max_bytes: usize) -> String {
        let mut out = String::new();
        for item in &self.doc.items {
            let Some(entry) = self.cache.get(&item.id) else {
                continue;
            };
            if !entry.blocks.is_empty() {
                for block in &entry.blocks {
                    if block.text.is_empty() {
                        continue;
                    }
                    if !out.is_empty() {
                        out.push('\n');
                    }
                    out.push_str(&block.text);
                    if out.len() >= max_bytes {
                        out.truncate(floor_char_boundary(&out, max_bytes));
                        return out;
                    }
                }
            } else if !entry.plain_text.is_empty() {
                if !out.is_empty() {
                    out.push_str("\n\n");
                }
                out.push_str(&entry.plain_text);
                if out.len() >= max_bytes {
                    out.truncate(floor_char_boundary(&out, max_bytes));
                    return out;
                }
            }
        }
        out
    }

    fn item_index_near_y(&self, doc_y: f32) -> usize {
        if self.item_tops.is_empty() {
            return 0;
        }
        let p = self.item_tops.partition_point(|&top| top <= doc_y);
        p.saturating_sub(1).min(self.item_tops.len() - 1)
    }

    fn hit_box_at(&self, x: f32, y: f32) -> Option<ConvHitBox> {
        let doc_y = (y - self.last_area.y) + self.scroll_y;
        let idx = self.item_index_near_y(doc_y);
        let lo = idx.saturating_sub(1);
        let hi = (idx + 2).min(self.doc.items.len());
        let lx = x - self.last_col_x;
        for item_idx in lo..hi {
            let item = &self.doc.items[item_idx];
            let Some(entry) = self.cache.get(&item.id) else {
                continue;
            };
            let ly = doc_y - self.item_tops[item_idx];
            if ly < -4.0 || ly > entry.height + 4.0 {
                continue;
            }
            for hit in entry.hits.iter().rev() {
                if hit.rect.contains(lx, ly) {
                    return Some(hit.clone());
                }
            }
        }
        None
    }

    fn hit_char_pos(&self, x: f32, y: f32, clamp_gaps: bool) -> Option<usize> {
        if self.doc.items.is_empty() || self.total_chars == 0 {
            return None;
        }
        let doc_y = (y - self.last_area.y) + self.scroll_y;
        let doc_x = x - self.last_col_x;

        if clamp_gaps {
            if let Some(&first_top) = self.item_tops.first()
                && doc_y < first_top - 4.0
            {
                return Some(0);
            }
            if let (Some(&last_top), Some(&last_h)) =
                (self.item_tops.last(), self.item_heights.last())
                && doc_y > last_top + last_h + 4.0
            {
                return Some(self.total_chars);
            }
        }

        let mut best: Option<(f32, usize)> = None;
        let y_pad = if clamp_gaps { 100.0 } else { 18.0 };

        let center = self.item_index_near_y(doc_y);
        let lo = center.saturating_sub(3);
        let hi = (center + 4).min(self.doc.items.len());

        for item_idx in lo..hi {
            let item_top = self.item_tops[item_idx];
            let item_h = self.item_heights[item_idx];
            if doc_y < item_top - y_pad || doc_y > item_top + item_h + y_pad {
                continue;
            }
            let item = &self.doc.items[item_idx];
            let Some(entry) = self.cache.get(&item.id) else {
                continue;
            };
            if entry.char_count == 0 {
                continue;
            }
            let item_char_start = self.item_char_starts[item_idx];
            let local_y = doc_y - item_top;

            // Check `text_runs`
            for run in &entry.text_runs {
                let run_len = run.advances.len();
                if run_len == 0 {
                    continue;
                }
                let dy = (local_y - (run.baseline - run.size * 0.35)).abs();
                if !clamp_gaps && dy > run.size * 1.25 {
                    continue;
                }
                let (col, x_err) = hit_advances(doc_x, run.x, &run.advances);
                let dist = dy * 8.0 + x_err;
                let pos = item_char_start + run.char_start + col.min(run_len);
                if best.is_none_or(|(d, _)| dist < d) {
                    best = Some((dist, pos));
                }
            }

            // Check Markdown `LaidBlock`s
            if !entry.blocks.is_empty() {
                for (bi, block) in entry.blocks.iter().enumerate() {
                    let b_top = entry.md_y_offset + entry.block_tops[bi];
                    if local_y < b_top - y_pad || local_y > b_top + block.height + y_pad {
                        continue;
                    }
                    let b_local_y = local_y - b_top;
                    let b_global_start = item_char_start + entry.block_char_starts[bi];
                    for (bitem_idx, bitem) in block.items.iter().enumerate() {
                        if let Item::Text {
                            x: ix,
                            baseline,
                            size,
                            span: Some(sp),
                            ..
                        } = bitem
                        {
                            let sp_len = sp.advances.len();
                            if sp_len == 0 {
                                continue;
                            }
                            let dy = (b_local_y - (*baseline - *size * 0.35)).abs();
                            if !clamp_gaps && dy > *size * 1.25 {
                                continue;
                            }
                            let bitem_u32 = bitem_idx as u32;
                            let hscroll_dx = block
                                .scrolls
                                .iter()
                                .enumerate()
                                .find(|(_, sc)| sc.items.contains(&bitem_u32))
                                .map(|(si, _)| {
                                    -self
                                        .hscroll
                                        .get(&(item_idx, bi, si))
                                        .copied()
                                        .unwrap_or(0.0)
                                })
                                .unwrap_or(0.0);
                            let (col, x_err) = hit_advances(doc_x, *ix + hscroll_dx, &sp.advances);
                            let dist = dy * 8.0 + x_err;
                            let pos = b_global_start + sp.start + col.min(sp_len);
                            if best.is_none_or(|(d, _)| dist < d) {
                                best = Some((dist, pos));
                            }
                        }
                    }
                }
            }
        }

        if let Some((_, pos)) = best {
            return Some(pos);
        }

        if clamp_gaps {
            // Fall back to nearest selectable item vertically when dragging across large gaps.
            let mut nearest: Option<(f32, usize, usize)> = None;
            for item_idx in 0..self.doc.items.len() {
                let item = &self.doc.items[item_idx];
                let Some(entry) = self.cache.get(&item.id) else {
                    continue;
                };
                if entry.char_count == 0 {
                    continue;
                }
                let top = self.item_tops[item_idx];
                let mid = top + entry.height * 0.5;
                let d = (doc_y - mid).abs();
                if nearest.is_none_or(|(nd, _, _)| d < nd) {
                    let pos = if doc_y <= top {
                        self.item_char_starts[item_idx]
                    } else {
                        self.item_char_starts[item_idx] + entry.char_count
                    };
                    nearest = Some((d, item_idx, pos));
                }
            }
            return nearest.map(|(_, _, pos)| pos);
        }
        None
    }

    fn block_bounds_at(&self, pos: usize) -> (usize, usize) {
        for (item_idx, item) in self.doc.items.iter().enumerate() {
            let Some(entry) = self.cache.get(&item.id) else {
                continue;
            };
            let i0 = self.item_char_starts[item_idx];
            let i1 = i0 + entry.char_count;
            if pos >= i0 && pos <= i1 {
                if !entry.blocks.is_empty() {
                    let local = pos - i0;
                    for (bi, block) in entry.blocks.iter().enumerate() {
                        let b0 = entry.block_char_starts[bi];
                        let b1 = b0 + block.chars;
                        if local >= b0 && local <= b1 {
                            return (i0 + b0, i0 + b1);
                        }
                    }
                }
                return (i0, i1);
            }
        }
        (pos, pos)
    }

    fn word_bounds_at(&self, pos: usize) -> (usize, usize) {
        for (item_idx, item) in self.doc.items.iter().enumerate() {
            let Some(entry) = self.cache.get(&item.id) else {
                continue;
            };
            let i0 = self.item_char_starts[item_idx];
            let i1 = i0 + entry.char_count;
            if pos < i0 || pos > i1 {
                continue;
            }
            let local = pos - i0;
            if !entry.blocks.is_empty() {
                for (bi, block) in entry.blocks.iter().enumerate() {
                    let b0 = entry.block_char_starts[bi];
                    let b1 = b0 + block.chars;
                    if local >= b0 && local <= b1 {
                        let (s, e) = word_range_in_str(&block.text, local - b0);
                        return (i0 + b0 + s, i0 + b0 + e);
                    }
                }
            } else {
                let (s, e) = word_range_in_str(&entry.plain_text, local);
                return (i0 + s, i0 + e);
            }
        }
        (pos, pos)
    }
}

fn action_to_pending(action: ConvHitAction) -> PendingAction {
    match action {
        ConvHitAction::LoadEarlier => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: "load_earlier".to_owned(),
        },
        ConvHitAction::TogglePromptExpand { turn_id } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("toggle_prompt_expand\t{turn_id}"),
        },
        ConvHitAction::CopyPrompt { turn_id } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("copy_prompt\t{turn_id}"),
        },
        ConvHitAction::SteerPrompt { turn_id } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("steer_prompt\t{turn_id}"),
        },
        ConvHitAction::OpenImage {
            turn_id,
            attachment_id,
        } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("open_image\t{turn_id}\t{attachment_id}"),
        },
        ConvHitAction::ToggleMessageExpand { turn_id, block_id } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("toggle_message_expand\t{turn_id}\t{block_id}"),
        },
        ConvHitAction::ToggleToolGroup { turn_id, group_id } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("toggle_tool_group\t{turn_id}\t{group_id}"),
        },
        ConvHitAction::ToggleToolStep { turn_id, tool_id } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("toggle_tool_step\t{turn_id}\t{tool_id}"),
        },
        ConvHitAction::OpenFile { path } => PendingAction {
            kind: WincActionKind::OpenFile,
            payload: path,
        },
        ConvHitAction::OpenDiff { turn_id, diff_id } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("open_diff\t{turn_id}\t{diff_id}"),
        },
        ConvHitAction::ToggleDiffCard { turn_id } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("toggle_diff_card\t{turn_id}"),
        },
        ConvHitAction::OpenSubagent {
            turn_id,
            subagent_id,
        } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("open_subagent\t{turn_id}\t{subagent_id}"),
        },
        ConvHitAction::OpenSubagentDiff {
            turn_id,
            subagent_id,
        } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("open_subagent_diff\t{turn_id}\t{subagent_id}"),
        },
        ConvHitAction::OpenTurnSubagentsDiff { turn_id } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("open_turn_subagents_diff\t{turn_id}"),
        },
        ConvHitAction::ToggleSubagentsCard { turn_id } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("toggle_subagents_card\t{turn_id}"),
        },
        ConvHitAction::ToggleChecklistCard { turn_id } => PendingAction {
            kind: WincActionKind::ConvAction,
            payload: format!("toggle_checklist_card\t{turn_id}"),
        },
    }
}

// ============================================================================
// Per-Item Layout Builders
// ============================================================================

#[allow(clippy::too_many_arguments)]
fn layout_item(
    item: &ConvItem,
    entry: &mut ItemCacheEntry,
    frame: &mut Frame<'_>,
    col_w: f32,
    base_font: f32,
    palette: &Palette,
    conv_pal: &ConvPalette,
    base_dir: Option<&PathBuf>,
    images: &HashMap<PathBuf, ImageSlot>,
    toggled_details: &HashSet<u64>,
    wanted_images: &mut Vec<PathBuf>,
) {
    entry.chrome.clear();
    entry.text_runs.clear();
    entry.blocks.clear();
    entry.block_tops.clear();
    entry.block_char_starts.clear();
    entry.hits.clear();
    entry.contexts.clear();
    entry.prompt_bubble_rect = None;
    entry.plain_text.clear();
    entry.char_count = 0;
    entry.height = 0.0;
    entry.md_y_offset = 0.0;
    entry.has_spinner = false;

    match &item.kind {
        ConvItemKind::LoadEarlierBanner { label, loading } => {
            layout_load_earlier(entry, frame, col_w, label, *loading, conv_pal);
        }
        ConvItemKind::UserBubble {
            text,
            copy_text,
            timestamp,
            expand_label,
            copied,
            attachments,
            file_attachments,
            steer_label,
        } => {
            layout_user_bubble(
                entry,
                frame,
                col_w,
                &item.turn_id,
                text,
                copy_text,
                timestamp,
                expand_label,
                *copied,
                attachments,
                file_attachments,
                steer_label,
                conv_pal,
                wanted_images,
            );
        }
        ConvItemKind::AssistantMarkdown {
            markdown,
            font_scale,
            expand_label,
            footer_meta,
            ..
        } => {
            layout_assistant_markdown(
                entry,
                frame,
                col_w,
                base_font * *font_scale,
                &item.turn_id,
                &item.id,
                markdown,
                expand_label,
                footer_meta,
                palette,
                conv_pal,
                base_dir,
                images,
                toggled_details,
                wanted_images,
            );
        }
        ConvItemKind::ToolGroup {
            summary,
            is_running,
            is_expanded,
            steps,
        } => {
            layout_tool_group(
                entry,
                frame,
                col_w,
                &item.turn_id,
                &item.id,
                summary,
                *is_running,
                *is_expanded,
                steps,
                conv_pal,
            );
        }
        ConvItemKind::ChangedFilesCard {
            title,
            additions,
            deletions,
            view_diff_label,
            footer_toggle_label,
            files,
        } => {
            layout_changed_files_card(
                entry,
                frame,
                col_w,
                &item.turn_id,
                title,
                *additions,
                *deletions,
                view_diff_label,
                footer_toggle_label,
                files,
                conv_pal,
            );
        }
        ConvItemKind::StatusRow { kind, text } => {
            layout_status_row(entry, frame, col_w, *kind, text, conv_pal);
        }
        ConvItemKind::SubagentsCard {
            title,
            running_label,
            files_summary,
            additions,
            deletions,
            has_diff_stats,
            view_diff_label,
            footer_toggle_label,
            runs,
        } => {
            layout_subagents_card(
                entry,
                frame,
                col_w,
                &item.turn_id,
                title,
                running_label,
                files_summary,
                *additions,
                *deletions,
                *has_diff_stats,
                view_diff_label,
                footer_toggle_label,
                runs,
                conv_pal,
            );
        }
        ConvItemKind::ChecklistCard {
            count_label,
            summary,
            explanation,
            progress,
            tone,
            is_running,
            is_expanded,
            steps,
        } => {
            layout_checklist_card(
                entry,
                frame,
                col_w,
                &item.turn_id,
                count_label,
                summary,
                explanation,
                *progress,
                *tone,
                *is_running,
                *is_expanded,
                steps,
                conv_pal,
            );
        }
    }
}

fn layout_load_earlier(
    entry: &mut ItemCacheEntry,
    frame: &mut Frame<'_>,
    col_w: f32,
    label: &str,
    loading: bool,
    pal: &ConvPalette,
) {
    let font_size = 12.0;
    let m = frame.metrics(FontKind::Ui, font_size);
    let text_w = frame.measure_faux(FontKind::Ui, FAUX_BOLD, font_size, label);
    let icon_w = 18.0;
    let btn_w = (text_w + icon_w + 24.0).min(col_w);
    let btn_h = 28.0;
    let bx = ((col_w - btn_w) * 0.5).max(0.0);
    let btn_rect = Rect::new(bx, 0.0, btn_w, btn_h);

    entry.chrome.push(ConvDrawOp::Rounded {
        rect: btn_rect,
        color: pal.card_bg,
        radius: 8.0,
    });
    entry.chrome.push(ConvDrawOp::HoverFill {
        hit_rect: btn_rect,
        draw_rect: btn_rect,
        color: pal.hover_bg,
        radii: [8.0; 4],
    });
    entry.chrome.push(ConvDrawOp::RoundedBorder {
        rect: btn_rect,
        color: pal.border,
        radius: 8.0,
        width: 1.0,
    });

    let icon_cx = bx + 16.0;
    let icon_cy = btn_h * 0.5;
    if loading {
        entry.has_spinner = true;
        entry.chrome.push(ConvDrawOp::Spinner {
            cx: icon_cx,
            cy: icon_cy,
            r: 4.5,
            color: pal.text_secondary,
        });
    } else {
        // Subtle up-arrow icon inside circle
        entry.chrome.push(ConvDrawOp::StrokeIcon {
            strokes: vec![
                Stroke::Circle(icon_cx, icon_cy, 5.5),
                Stroke::Line(icon_cx, icon_cy + 2.5, icon_cx, icon_cy - 2.5),
                Stroke::Line(icon_cx - 2.2, icon_cy - 0.3, icon_cx, icon_cy - 2.5),
                Stroke::Line(icon_cx + 2.2, icon_cy - 0.3, icon_cx, icon_cy - 2.5),
            ],
            width: 1.1,
            color: pal.text_secondary,
            hover_rect: Some(btn_rect),
            hover_color: Some(pal.text_primary),
            only_on_hover_rect: None,
        });
    }

    let ty = (btn_h + m.ascent - m.descent) * 0.5;
    entry.chrome.push(ConvDrawOp::UiLabel {
        x: bx + 28.0,
        baseline: ty,
        font: FontKind::Ui,
        faux: FAUX_NONE,
        size: font_size,
        text: label.into(),
        color: pal.text_secondary,
        hover_rect: Some(btn_rect),
        hover_color: Some(pal.text_primary),
        only_on_hover_rect: None,
        clip: Some(btn_rect),
    });

    if !loading {
        entry.hits.push(ConvHitBox {
            rect: btn_rect,
            action: ConvHitAction::LoadEarlier,
            allows_drag_select: false,
        });
    }
    entry.height = btn_h;
}

#[allow(clippy::too_many_arguments)]
fn layout_user_bubble(
    entry: &mut ItemCacheEntry,
    frame: &mut Frame<'_>,
    col_w: f32,
    turn_id: &str,
    text: &str,
    copy_text: &str,
    timestamp: &str,
    expand_label: &str,
    copied: bool,
    attachments: &[ConvAttachment],
    file_attachments: &[ConvFileAttachment],
    steer_label: &str,
    pal: &ConvPalette,
    wanted_images: &mut Vec<PathBuf>,
) {
    let _ = copy_text;
    let font_size = 13.0;
    let pad_x = 14.0;
    let pad_y = 10.0;
    let line_gap = 3.5;
    let max_bubble_w = (col_w - 48.0).clamp(160.0, 620.0);
    let max_inner_w = (max_bubble_w - pad_x * 2.0).max(80.0);

    let trimmed = text.trim();
    let wrapped = if trimmed.is_empty() {
        Vec::new()
    } else {
        wrap_text(frame, FontKind::Ui, FAUX_NONE, font_size, text, max_inner_w)
    };

    let m = frame.metrics(FontKind::Ui, font_size);
    let line_h = (m.ascent + m.descent + line_gap).ceil();

    // Pre-measure composer-style file attachment chips so bubble width fits them cleanly.
    let chip_pad_left = 7.0;
    let chip_pad_right = 9.0;
    let chip_icon_slot = 20.0;
    let chip_icon_gap = 6.0;
    let chip_gap = 6.0;
    let chip_max_text_w = (148.0_f32).min((max_inner_w - chip_pad_left - chip_icon_slot - chip_icon_gap - chip_pad_right).max(40.0));
    let chip_has_any_subtitle = file_attachments.iter().any(|f| !f.subtitle.is_empty());
    let chip_h = if chip_has_any_subtitle { 38.0 } else { 30.0 };
    let chip_name_m = frame.metrics(FontKind::Ui, 11.0);
    let chip_sub_m = frame.metrics(FontKind::Mono, 9.5);

    struct MeasuredFileChip<'a> {
        att: &'a ConvFileAttachment,
        name: String,
        subtitle: String,
        width: f32,
    }
    let mut measured_chips = Vec::with_capacity(file_attachments.len());
    for fa in file_attachments {
        let (name_text, _, name_w) =
            truncate_tail_line(frame, FontKind::Ui, FAUX_BOLD, 11.0, &fa.name, chip_max_text_w);
        let (sub_text, sub_w) = if fa.subtitle.is_empty() {
            (String::new(), 0.0)
        } else {
            let (s, _, sw) =
                truncate_tail_line(frame, FontKind::Mono, FAUX_NONE, 9.5, &fa.subtitle, chip_max_text_w);
            (s, sw)
        };
        let text_w = name_w.max(sub_w);
        let chip_w = (chip_pad_left + chip_icon_slot + chip_icon_gap + text_w + chip_pad_right)
            .min(max_inner_w);
        measured_chips.push(MeasuredFileChip {
            att: fa,
            name: name_text,
            subtitle: sub_text,
            width: chip_w,
        });
    }

    // Compute natural bubble width so short prompts form a compact right-aligned pill!
    let mut inner_w = 0.0f32;
    for line in &wrapped {
        inner_w = inner_w.max(line.width);
    }
    if !measured_chips.is_empty() {
        let mut row_w = 0.0f32;
        for (i, chip) in measured_chips.iter().enumerate() {
            if i == 0 {
                row_w = chip.width;
            } else if row_w + chip_gap + chip.width <= max_inner_w + 0.5 {
                row_w += chip_gap + chip.width;
            } else {
                inner_w = inner_w.max(row_w);
                row_w = chip.width;
            }
        }
        inner_w = inner_w.max(row_w);
    }
    if !attachments.is_empty() {
        let thumb_row_w = (attachments.len() as f32) * 84.0
            + ((attachments.len().saturating_sub(1)) as f32) * 8.0;
        inner_w = inner_w.max(thumb_row_w.min(max_inner_w));
    }
    if !expand_label.is_empty() {
        let ew = frame.measure(FontKind::Ui, 11.0, expand_label);
        inner_w = inner_w.max(ew);
    }

    let bubble_w = (inner_w + pad_x * 2.0).clamp(44.0, max_bubble_w);
    let bubble_x = (col_w - bubble_w).max(0.0);

    let mut cur_y = pad_y;
    let mut char_cursor = 0usize;
    let mut plain = String::new();

    // Render file attachment chips ABOVE the prompt text to mirror the composer layout.
    if !measured_chips.is_empty() {
        let mut cx = bubble_x + pad_x;
        let max_right = bubble_x + bubble_w - pad_x + 0.5;
        let chip_fill = pal.card_bg;
        for chip in &measured_chips {
            if cx + chip.width > max_right && cx > bubble_x + pad_x {
                cx = bubble_x + pad_x;
                cur_y += chip_h + chip_gap;
            }
            let r = Rect::new(cx, cur_y, chip.width, chip_h);
            entry.chrome.push(ConvDrawOp::Rounded {
                rect: r,
                color: chip_fill,
                radius: 8.0,
            });
            entry.chrome.push(ConvDrawOp::HoverFill {
                hit_rect: r,
                draw_rect: r,
                color: pal.hover_bg,
                radii: [8.0; 4],
            });
            entry.chrome.push(ConvDrawOp::RoundedBorder {
                rect: r,
                color: pal.border,
                radius: 8.0,
                width: 1.0,
            });
            let icon_cx = r.x + chip_pad_left + chip_icon_slot * 0.5;
            let icon_cy = r.y + r.h * 0.5;
            let icon_strokes = if chip.att.is_dir {
                folder_icon(icon_cx, icon_cy)
            } else {
                tool_category_icon(1, icon_cx, icon_cy)
            };
            entry.chrome.push(ConvDrawOp::StrokeIcon {
                strokes: icon_strokes,
                width: 1.25,
                color: pal.highlight_fg,
                hover_rect: None,
                hover_color: None,
                only_on_hover_rect: None,
            });

            let text_x = r.x + chip_pad_left + chip_icon_slot + chip_icon_gap;
            let text_clip = Rect::new(
                text_x,
                r.y,
                (r.right() - chip_pad_right - text_x).max(0.0),
                r.h,
            );
            if !chip.subtitle.is_empty() {
                let text_block_h = chip_name_m.ascent + chip_name_m.descent + 1.5 + chip_sub_m.ascent + chip_sub_m.descent;
                let text_top = r.y + (r.h - text_block_h) * 0.5;
                let name_base = text_top + chip_name_m.ascent;
                let sub_base = name_base + chip_name_m.descent + 1.5 + chip_sub_m.ascent;
                entry.chrome.push(ConvDrawOp::UiLabel {
                    x: text_x,
                    baseline: name_base,
                    font: FontKind::Ui,
                    faux: FAUX_BOLD,
                    size: 11.0,
                    text: chip.name.as_str().into(),
                    color: pal.text_primary,
                    hover_rect: None,
                    hover_color: None,
                    only_on_hover_rect: None,
                    clip: Some(text_clip),
                });
                entry.chrome.push(ConvDrawOp::UiLabel {
                    x: text_x,
                    baseline: sub_base,
                    font: FontKind::Mono,
                    faux: FAUX_NONE,
                    size: 9.5,
                    text: chip.subtitle.as_str().into(),
                    color: pal.text_dim,
                    hover_rect: None,
                    hover_color: None,
                    only_on_hover_rect: None,
                    clip: Some(text_clip),
                });
            } else {
                let name_base = r.y + (r.h + chip_name_m.ascent - chip_name_m.descent) * 0.5;
                entry.chrome.push(ConvDrawOp::UiLabel {
                    x: text_x,
                    baseline: name_base,
                    font: FontKind::Ui,
                    faux: FAUX_BOLD,
                    size: 11.0,
                    text: chip.name.as_str().into(),
                    color: pal.text_primary,
                    hover_rect: None,
                    hover_color: None,
                    only_on_hover_rect: None,
                    clip: Some(text_clip),
                });
            }

            if !chip.att.path.is_empty() {
                entry.hits.push(ConvHitBox {
                    rect: r,
                    action: ConvHitAction::OpenFile {
                        path: chip.att.path.clone(),
                    },
                    allows_drag_select: false,
                });
            }
            entry.contexts.push(ConvContextBox {
                rect: r,
                descriptor: format!("file_attachment\t{turn_id}\t{}", chip.att.id),
            });
            cx += chip.width + chip_gap;
        }
        cur_y += chip_h;
        if !wrapped.is_empty() || !attachments.is_empty() {
            cur_y += 8.0;
        }
    }

    for (li, line) in wrapped.iter().enumerate() {
        if li > 0 {
            plain.push('\n');
            char_cursor += 1;
        }
        let baseline = cur_y + m.ascent;
        entry.text_runs.push(ConvTextRun {
            x: bubble_x + pad_x,
            baseline,
            font: FontKind::Ui,
            faux: FAUX_NONE,
            size: font_size,
            color: pal.text_primary,
            hover_rect: None,
            hover_color: None,
            text: line.text.as_str().into(),
            char_start: char_cursor,
            advances: line.advances.as_slice().into(),
            clip: None,
            strikethrough: false,
            strike_color: pal.text_dim,
        });
        plain.push_str(&line.text);
        char_cursor += line.advances.len();
        cur_y += line_h;
    }

    if !attachments.is_empty() {
        if !wrapped.is_empty() {
            cur_y += 6.0;
        }
        let thumb_w = 84.0;
        let thumb_h = 64.0;
        let gap = 8.0;
        let mut tx = bubble_x + pad_x;
        let max_right = bubble_x + bubble_w - pad_x + 0.5;
        for att in attachments {
            if tx + thumb_w > max_right && tx > bubble_x + pad_x {
                tx = bubble_x + pad_x;
                cur_y += thumb_h + gap;
            }
            let r = Rect::new(tx, cur_y, thumb_w, thumb_h);
            let p = PathBuf::from(&att.path);
            wanted_images.push(p.clone());
            entry.chrome.push(ConvDrawOp::ImageThumb {
                rect: r,
                path: p,
                ordinal: att.ordinal,
            });
            entry.hits.push(ConvHitBox {
                rect: r,
                action: ConvHitAction::OpenImage {
                    turn_id: turn_id.to_owned(),
                    attachment_id: att.id.clone(),
                },
                allows_drag_select: false,
            });
            entry.contexts.push(ConvContextBox {
                rect: r,
                descriptor: format!("image\t{turn_id}\t{}", att.id),
            });
            tx += thumb_w + gap;
        }
        cur_y += thumb_h;
    }

    if !expand_label.is_empty() {
        cur_y += 6.0;
        let em = frame.metrics(FontKind::Ui, 11.0);
        let ew = frame.measure(FontKind::Ui, 11.0, expand_label);
        let er = Rect::new(bubble_x + pad_x, cur_y, ew + 8.0, em.ascent + em.descent + 4.0);
        entry.chrome.push(ConvDrawOp::UiLabel {
            x: bubble_x + pad_x,
            baseline: cur_y + em.ascent,
            font: FontKind::Ui,
            faux: FAUX_NONE,
            size: 11.0,
            text: expand_label.into(),
            color: pal.text_secondary,
            hover_rect: Some(er),
            hover_color: Some(pal.text_primary),
            only_on_hover_rect: None,
            clip: None,
        });
        entry.hits.push(ConvHitBox {
            rect: er,
            action: ConvHitAction::TogglePromptExpand {
                turn_id: turn_id.to_owned(),
            },
            allows_drag_select: false,
        });
        cur_y += em.ascent + em.descent + 2.0;
    }

    let ended_with_text = !wrapped.is_empty() && attachments.is_empty() && expand_label.is_empty();
    let bubble_h = (cur_y + pad_y - if ended_with_text { line_gap * 0.5 } else { 0.0 }).max(36.0);
    let bubble_rect = Rect::new(bubble_x, 0.0, bubble_w, bubble_h);
    entry.prompt_bubble_rect = Some(bubble_rect);

    // Insert bubble background + border BEFORE thumbnails/labels so they paint behind.
    let bg_ops = [
        ConvDrawOp::Rounded {
            rect: bubble_rect,
            color: pal.user_bubble_bg,
            radius: 16.0,
        },
        ConvDrawOp::RoundedBorder {
            rect: bubble_rect,
            color: pal.border,
            radius: 16.0,
            width: 1.0,
        },
    ];
    entry.chrome.splice(0..0, bg_ops);

    // Footer row (optional always-visible steer pill + hover timestamp & copy icon) below bubble
    let has_steer = !steer_label.is_empty();
    let footer_h = if has_steer { 24.0 } else { 18.0 };
    let footer_y = bubble_h + 4.0;
    let hover_zone = Rect::new(bubble_x - 24.0, 0.0, bubble_w + 24.0, bubble_h + footer_h + 6.0);

    let mut right_edge = col_w - 4.0;
    if has_steer {
        let sm = frame.metrics(FontKind::Ui, 11.0);
        let sw = frame.measure_faux(FontKind::Ui, FAUX_BOLD, 11.0, steer_label);
        let pill_h = 20.0;
        let icon_w = 8.0;
        let pill_w = 8.0 + icon_w + 4.0 + sw + 9.0;
        let pill = Rect::new((right_edge - pill_w).max(0.0), footer_y, pill_w, pill_h);
        entry.chrome.push(ConvDrawOp::Rounded {
            rect: pill,
            color: pal.highlight_fg.alpha(0.14),
            radius: 10.0,
        });
        entry.chrome.push(ConvDrawOp::HoverFill {
            hit_rect: pill,
            draw_rect: pill,
            color: pal.highlight_fg.alpha(0.24),
            radii: [10.0; 4],
        });
        entry.chrome.push(ConvDrawOp::RoundedBorder {
            rect: pill,
            color: pal.highlight_fg.alpha(0.36),
            radius: 10.0,
            width: 1.0,
        });
        entry.chrome.push(ConvDrawOp::StrokeIcon {
            strokes: bolt_icon(pill.x + 8.0, pill.y + (pill.h - 10.0) * 0.5),
            width: 1.35,
            color: pal.highlight_fg,
            hover_rect: Some(pill),
            hover_color: Some(pal.highlight_fg),
            only_on_hover_rect: None,
        });
        entry.chrome.push(ConvDrawOp::UiLabel {
            x: pill.x + 8.0 + icon_w + 4.0,
            baseline: pill.y + (pill.h + sm.ascent - sm.descent) * 0.5,
            font: FontKind::Ui,
            faux: FAUX_BOLD,
            size: 11.0,
            text: steer_label.into(),
            color: pal.highlight_fg,
            hover_rect: Some(pill),
            hover_color: Some(pal.highlight_fg),
            only_on_hover_rect: None,
            clip: None,
        });
        entry.hits.push(ConvHitBox {
            rect: pill,
            action: ConvHitAction::SteerPrompt {
                turn_id: turn_id.to_owned(),
            },
            allows_drag_select: false,
        });
        right_edge = pill.x - 6.0;
    }

    let copy_btn_w = 18.0;
    let copy_btn_h = 16.0;
    let copy_btn_y = if has_steer { footer_y + 2.0 } else { footer_y };
    let copy_btn = Rect::new(right_edge - copy_btn_w, copy_btn_y, copy_btn_w, copy_btn_h);
    let icon_strokes = if copied {
        checkmark_icon(copy_btn.x + 4.0, copy_btn.y + 3.0, 10.0)
    } else {
        copy_icon(copy_btn.x + 4.0, copy_btn.y + 3.0)
    };
    entry.chrome.push(ConvDrawOp::StrokeIcon {
        strokes: icon_strokes,
        width: 1.2,
        color: if copied { pal.diff_added } else { pal.text_dim },
        hover_rect: Some(copy_btn),
        hover_color: Some(if copied {
            pal.diff_added
        } else {
            pal.text_primary
        }),
        only_on_hover_rect: if copied { None } else { Some(hover_zone) },
    });
    entry.hits.push(ConvHitBox {
        rect: copy_btn,
        action: ConvHitAction::CopyPrompt {
            turn_id: turn_id.to_owned(),
        },
        allows_drag_select: false,
    });

    if !timestamp.is_empty() {
        let tm = frame.metrics(FontKind::Ui, 10.5);
        let tw = frame.measure(FontKind::Ui, 10.5, timestamp);
        entry.chrome.push(ConvDrawOp::UiLabel {
            x: copy_btn.x - tw - 8.0,
            baseline: copy_btn_y + tm.ascent + 1.0,
            font: FontKind::Ui,
            faux: FAUX_NONE,
            size: 10.5,
            text: timestamp.into(),
            color: pal.text_dim,
            hover_rect: None,
            hover_color: None,
            only_on_hover_rect: if copied { None } else { Some(hover_zone) },
            clip: None,
        });
    }

    // Enclosing context box (inserted first so image context boxes take precedence)
    entry.contexts.insert(
        0,
        ConvContextBox {
            rect: bubble_rect,
            descriptor: format!("prompt\t{turn_id}"),
        },
    );

    entry.plain_text = plain;
    entry.char_count = char_cursor;
    entry.height = bubble_h + footer_h;
}

#[allow(clippy::too_many_arguments)]
fn layout_assistant_markdown(
    entry: &mut ItemCacheEntry,
    frame: &mut Frame<'_>,
    col_w: f32,
    base: f32,
    turn_id: &str,
    block_id: &str,
    markdown: &str,
    expand_label: &str,
    footer_meta: &str,
    palette: &Palette,
    conv_pal: &ConvPalette,
    base_dir: Option<&PathBuf>,
    images: &HashMap<PathBuf, ImageSlot>,
    toggled_details: &HashSet<u64>,
    wanted_images: &mut Vec<PathBuf>,
) {
    let parsed = entry.parsed_md.get_or_insert_with(|| {
        let mut parsed = winc_preview::markdown::parse(markdown);
        expand_table_details(&mut parsed.blocks);
        parsed
    });

    let colors = TypesetColors::new(
        palette.text,
        palette.text_muted,
        palette.accent,
        palette.dark,
    );
    let token_fn = |kind| palette.token(kind);
    let base_dir_owned = base_dir.cloned();
    let image_path_fn = move |raw: &str| -> Option<PathBuf> {
        let trimmed = raw.trim();
        if trimmed.is_empty()
            || trimmed.starts_with("http://")
            || trimmed.starts_with("https://")
            || trimmed.starts_with("data:")
        {
            return None;
        }
        let decoded = percent_decode(trimmed);
        let p = PathBuf::from(&decoded);
        if p.is_absolute() {
            return Some(p);
        }
        base_dir_owned.as_ref().map(|b| b.join(p))
    };

    let mut seen_hashes: HashMap<u64, u32> = HashMap::new();
    let mut y = 2.0f32;
    let mut prev_bottom = 0.0f32;
    let mut total_chars = 0usize;

    for (idx, block) in parsed.blocks.iter().enumerate() {
        let (top_m, bot_m) = margins(block, base, false);
        if idx > 0 {
            y += prev_bottom.max(top_m);
        }
        let bh = {
            let mut h = std::collections::hash_map::DefaultHasher::new();
            block.hash(&mut h);
            h.finish()
        };
        let repeat = {
            let slot = seen_hashes.entry(bh).or_default();
            let cur = *slot;
            *slot += 1;
            cur
        };

        let mut cx = Cx {
            frame,
            base,
            token: &token_fn,
            surface: conv_pal.canvas_bg,
            accent: palette.accent,
            colors,
            dark: palette.dark,
            images,
            image_path: &image_path_fn,
            wanted: Vec::new(),
            memo: &mut entry.memo,
            toggled: toggled_details,
            text: String::new(),
            chars: 0,
            raw: None,
            cell: None,
            preedit: false,
            line_numbers: false,
            tall: f32::INFINITY,
            repeat,
            toggles: HashMap::new(),
            bleed: (0.0, 0.0),
        };
        let env = Env {
            color: conv_pal.text_primary,
            depth: 0,
        };
        let mut out = Out::default();
        let flow_h = crate::markdown_layout::layout_block_strict(&mut cx, block, 0.0, 0.0, col_w, env, &mut out);
        for (p, _) in cx.wanted {
            wanted_images.push(p);
        }

        // Add subtle native row-hover highlight behind <details> disclosure headers
        // (skipping Mermaid diagram code blocks, which already draw their own pill).
        if !matches!(block, Block::Code { .. }) {
            for item in &out.items {
                if let Item::Link { rect, url } = item
                    && url.starts_with(DETAILS)
                {
                    let hit_rect = Rect::new(rect.x, y + rect.y, rect.w, rect.h);
                    let draw_rect =
                        Rect::new(rect.x - 4.0, y + rect.y - 2.0, rect.w + 8.0, rect.h + 4.0);
                    entry.chrome.push(ConvDrawOp::HoverFill {
                        hit_rect,
                        draw_rect,
                        color: conv_pal.hover_bg,
                        radii: [6.0; 4],
                    });
                }
            }
        }

        let chars = cx.chars;
        let mut laid = LaidBlock::new(
            flow_h,
            out.items,
            out.anchors,
            cx.text.into_boxed_str(),
            chars,
            Vec::new().into_boxed_slice(),
        );
        laid.scrolls = out.scrolls;
        laid.preview = out.preview;

        entry.block_tops.push(y);
        entry.block_char_starts.push(total_chars);
        total_chars += chars + 1;
        y += flow_h;
        prev_bottom = bot_m;
        entry.blocks.push(laid);
    }

    y += 4.0;

    if !expand_label.is_empty() {
        y += 4.0;
        let em = frame.metrics(FontKind::Ui, 11.5);
        let ew = frame.measure(FontKind::Ui, 11.5, expand_label);
        let er = Rect::new(0.0, y, ew + 8.0, em.ascent + em.descent + 4.0);
        entry.chrome.push(ConvDrawOp::UiLabel {
            x: 0.0,
            baseline: y + em.ascent,
            font: FontKind::Ui,
            faux: FAUX_NONE,
            size: 11.5,
            text: expand_label.into(),
            color: conv_pal.text_secondary,
            hover_rect: Some(er),
            hover_color: Some(conv_pal.text_primary),
            only_on_hover_rect: None,
            clip: None,
        });
        entry.hits.push(ConvHitBox {
            rect: er,
            action: ConvHitAction::ToggleMessageExpand {
                turn_id: turn_id.to_owned(),
                block_id: block_id.to_owned(),
            },
            allows_drag_select: false,
        });
        y += em.ascent + em.descent + 6.0;
    }

    if !footer_meta.is_empty() {
        y += 4.0;
        let fm = frame.metrics(FontKind::Mono, 10.5);
        entry.chrome.push(ConvDrawOp::UiLabel {
            x: 0.0,
            baseline: y + fm.ascent,
            font: FontKind::Mono,
            faux: FAUX_NONE,
            size: 10.5,
            text: footer_meta.into(),
            color: conv_pal.text_dim.alpha(0.70),
            hover_rect: None,
            hover_color: None,
            only_on_hover_rect: None,
            clip: None,
        });
        y += fm.ascent + fm.descent + 2.0;
    }

    entry.height = y.max(18.0);
    entry.char_count = total_chars;
    entry.contexts.push(ConvContextBox {
        rect: Rect::new(0.0, 0.0, col_w, entry.height),
        descriptor: format!("assistant\t{turn_id}\t{block_id}"),
    });
}

#[allow(clippy::too_many_arguments)]
fn layout_tool_group(
    entry: &mut ItemCacheEntry,
    frame: &mut Frame<'_>,
    col_w: f32,
    turn_id: &str,
    group_id: &str,
    summary: &str,
    is_running: bool,
    is_expanded: bool,
    steps: &[ConvToolStep],
    pal: &ConvPalette,
) {
    let mut y = 2.0f32;
    let mut char_cursor = 0usize;
    let mut plain = String::new();

    // Header row: [spinner?] `Worked for 1m 14s · 3 commands` `>`
    let header_font = 12.0;
    let hm = frame.metrics(FontKind::Ui, header_font);
    let header_h = (hm.ascent + hm.descent + 6.0).max(20.0);
    let mut hx = 0.0f32;

    if is_running {
        entry.has_spinner = true;
        entry.chrome.push(ConvDrawOp::Spinner {
            cx: 6.0,
            cy: y + header_h * 0.5,
            r: 4.5,
            color: pal.text_secondary,
        });
        hx += 18.0;
    }

    let chevron_space = 18.0;
    let max_summary_w = (col_w - hx - chevron_space).max(60.0);
    let (display_summary, summary_adv, summary_w) =
        truncate_tail_line(frame, FontKind::Ui, FAUX_NONE, header_font, summary, max_summary_w);

    let header_total_w = (hx + summary_w + chevron_space).min(col_w);
    let header_rect = Rect::new(0.0, y, header_total_w, header_h);

    let baseline = y + (header_h + hm.ascent - hm.descent) * 0.5;
    entry.text_runs.push(ConvTextRun {
        x: hx,
        baseline,
        font: FontKind::Ui,
        faux: FAUX_NONE,
        size: header_font,
        color: pal.text_secondary,
        hover_rect: Some(header_rect),
        hover_color: Some(pal.text_primary),
        text: display_summary.as_str().into(),
        char_start: char_cursor,
        advances: summary_adv.into_boxed_slice(),
        clip: Some(Rect::new(hx, y, max_summary_w + 2.0, header_h)),
        strikethrough: false,
        strike_color: pal.text_dim,
    });
    plain.push_str(&display_summary);
    char_cursor += display_summary.chars().count();

    // Chevron icon (`>` or `v`)
    let chev_x = hx + summary_w + 8.0;
    let chev_cy = y + header_h * 0.5;
    entry.chrome.push(ConvDrawOp::StrokeIcon {
        strokes: chevron_icon(chev_x, chev_cy, is_expanded, 3.2),
        width: 1.35,
        color: pal.text_dim,
        hover_rect: Some(header_rect),
        hover_color: Some(pal.text_secondary),
        only_on_hover_rect: None,
    });

    // Click toggles expand/collapse; dragging > 3.5pt selects right across the header!
    entry.hits.push(ConvHitBox {
        rect: header_rect,
        action: ConvHitAction::ToggleToolGroup {
            turn_id: turn_id.to_owned(),
            group_id: group_id.to_owned(),
        },
        allows_drag_select: true,
    });
    entry.contexts.push(ConvContextBox {
        rect: header_rect,
        descriptor: format!("tool_group\t{turn_id}\t{group_id}"),
    });

    y += header_h;

    if is_expanded {
        y += 6.0;
        let rail_start_y = y;
        let indent_x = 12.0;

        for step in steps {
            let row_start_y = y;
            let row_h = 24.0;
            let has_preview = !step.preview_path.is_empty();
            let preview_btn_w = if has_preview { 22.0 } else { 0.0 };
            let row_rect = Rect::new(indent_x, y, (col_w - indent_x).max(80.0), row_h);
            let main_btn_rect = Rect::new(
                indent_x,
                y,
                (row_rect.w - preview_btn_w).max(60.0),
                row_h,
            );

            entry.chrome.push(ConvDrawOp::HoverFill {
                hit_rect: row_rect,
                draw_rect: row_rect,
                color: pal.hover_bg,
                radii: [6.0; 4],
            });

            // Category icon
            let icon_color = match step.status {
                2 => pal.diff_deleted,
                1 => pal.waiting_dot,
                _ => pal.text_dim,
            };
            entry.chrome.push(ConvDrawOp::StrokeIcon {
                strokes: tool_category_icon(step.category, indent_x + 12.0, y + row_h * 0.5),
                width: 1.2,
                color: icon_color,
                hover_rect: None,
                hover_color: None,
                only_on_hover_rect: None,
            });

            // Right status / chevron reservation
            let right_reserve = 22.0 + if step.status != 0 { 16.0 } else { 0.0 };
            let title_x = indent_x + 26.0;
            let avail_w = (main_btn_rect.right() - title_x - right_reserve).max(40.0);

            let title_font = if step.category == 0 {
                FontKind::Mono
            } else {
                FontKind::Ui
            };
            let title_size = 12.0;
            let tm = frame.metrics(title_font, title_size);
            let title_max_w = if step.subtitle.is_empty() {
                avail_w
            } else {
                (avail_w * 0.68).max(60.0)
            };
            let (disp_title, title_adv, title_w) =
                truncate_tail_line(frame, title_font, FAUX_NONE, title_size, &step.title, title_max_w);

            plain.push('\n');
            char_cursor += 1;
            entry.text_runs.push(ConvTextRun {
                x: title_x,
                baseline: y + (row_h + tm.ascent - tm.descent) * 0.5,
                font: title_font,
                faux: FAUX_NONE,
                size: title_size,
                color: pal.text_secondary,
                hover_rect: Some(row_rect),
                hover_color: Some(pal.text_primary),
                text: disp_title.as_str().into(),
                char_start: char_cursor,
                advances: title_adv.into_boxed_slice(),
                clip: Some(Rect::new(title_x, y, title_max_w + 2.0, row_h)),
                strikethrough: false,
                strike_color: pal.text_dim,
            });
            plain.push_str(&disp_title);
            char_cursor += disp_title.chars().count();

            if !step.subtitle.is_empty() {
                let sub_x = title_x + title_w + 8.0;
                let sub_max_w = (main_btn_rect.right() - sub_x - right_reserve).max(0.0);
                if sub_max_w > 24.0 {
                    let sub_size = 11.0;
                    let sm = frame.metrics(FontKind::Mono, sub_size);
                    let (disp_sub, sub_adv, _) = truncate_middle_line(
                        frame,
                        FontKind::Mono,
                        FAUX_NONE,
                        sub_size,
                        &step.subtitle,
                        sub_max_w,
                    );
                    plain.push(' ');
                    char_cursor += 1;
                    entry.text_runs.push(ConvTextRun {
                        x: sub_x,
                        baseline: y + (row_h + sm.ascent - sm.descent) * 0.5,
                        font: FontKind::Mono,
                        faux: FAUX_NONE,
                        size: sub_size,
                        color: pal.text_dim,
                        hover_rect: None,
                        hover_color: None,
                        text: disp_sub.as_str().into(),
                        char_start: char_cursor,
                        advances: sub_adv.into_boxed_slice(),
                        clip: Some(Rect::new(sub_x, y, sub_max_w + 2.0, row_h)),
                        strikethrough: false,
                        strike_color: pal.text_dim,
                    });
                    plain.push_str(&disp_sub);
                    char_cursor += disp_sub.chars().count();
                }
            }

            // Status indicator (failed / running)
            let chev_cx = main_btn_rect.right() - 10.0;
            if step.status == 2 {
                entry.chrome.push(ConvDrawOp::CircleFill {
                    cx: chev_cx - 14.0,
                    cy: y + row_h * 0.5,
                    r: 3.5,
                    color: pal.diff_deleted,
                });
            } else if step.status == 1 {
                entry.has_spinner = true;
                entry.chrome.push(ConvDrawOp::Spinner {
                    cx: chev_cx - 14.0,
                    cy: y + row_h * 0.5,
                    r: 4.0,
                    color: pal.waiting_dot,
                });
            }

            entry.chrome.push(ConvDrawOp::StrokeIcon {
                strokes: chevron_icon(chev_cx, y + row_h * 0.5, step.is_expanded, 2.8),
                width: 1.25,
                color: pal.text_dim,
                hover_rect: Some(row_rect),
                hover_color: Some(pal.text_secondary),
                only_on_hover_rect: if step.is_expanded {
                    None
                } else {
                    Some(row_rect)
                },
            });

            entry.hits.push(ConvHitBox {
                rect: main_btn_rect,
                action: ConvHitAction::ToggleToolStep {
                    turn_id: turn_id.to_owned(),
                    tool_id: step.id.clone(),
                },
                allows_drag_select: true,
            });

            if has_preview {
                let p_rect = Rect::new(main_btn_rect.right(), y, preview_btn_w, row_h);
                entry.chrome.push(ConvDrawOp::StrokeIcon {
                    strokes: external_square_icon(p_rect.x + 6.0, p_rect.y + 7.0),
                    width: 1.15,
                    color: pal.text_dim.alpha(0.7),
                    hover_rect: Some(p_rect),
                    hover_color: Some(pal.text_primary),
                    only_on_hover_rect: None,
                });
                entry.hits.push(ConvHitBox {
                    rect: p_rect,
                    action: ConvHitAction::OpenFile {
                        path: step.preview_path.clone(),
                    },
                    allows_drag_select: false,
                });
            }

            y += row_h;

            // Expanded tool Input / Output card
            if step.is_expanded {
                y += 4.0;
                let card_x = indent_x + 18.0;
                let card_w = (col_w - card_x).max(120.0);
                let card_top = y;
                let inner_x = card_x + 10.0;
                let inner_w = (card_w - 20.0).max(80.0);
                let mut cy = card_top + 10.0;

                if !step.input_text.is_empty() {
                    cy = layout_code_section(
                        entry,
                        frame,
                        inner_x,
                        cy,
                        inner_w,
                        &step.input_label,
                        &step.input_text,
                        &mut plain,
                        &mut char_cursor,
                        pal,
                    );
                }
                if !step.output_text.is_empty() {
                    if !step.input_text.is_empty() {
                        cy += 8.0;
                    }
                    cy = layout_code_section(
                        entry,
                        frame,
                        inner_x,
                        cy,
                        inner_w,
                        &step.output_label,
                        &step.output_text,
                        &mut plain,
                        &mut char_cursor,
                        pal,
                    );
                } else if !step.empty_output_label.is_empty() {
                    if !step.input_text.is_empty() {
                        cy += 6.0;
                    }
                    let em = frame.metrics(FontKind::Ui, 10.5);
                    entry.chrome.push(ConvDrawOp::UiLabel {
                        x: inner_x,
                        baseline: cy + em.ascent,
                        font: FontKind::Ui,
                        faux: FAUX_NONE,
                        size: 10.5,
                        text: step.empty_output_label.as_str().into(),
                        color: pal.text_dim,
                        hover_rect: None,
                        hover_color: None,
                        only_on_hover_rect: None,
                        clip: None,
                    });
                    cy += em.ascent + em.descent + 2.0;
                }

                let card_h = (cy + 10.0 - card_top).max(32.0);
                let card_rect = Rect::new(card_x, card_top, card_w, card_h);
                // Insert card background behind its inner code blocks? We push before?
                // Actually `layout_code_section` only adds `text_runs` and `chrome` sub-rects;
                // insert card fill BEFORE any chrome added inside `layout_code_section`.
                let card_fill_idx = entry.chrome.len();
                // Push background + border cleanly by placing card chrome first if we track len.
                // Let's use a simpler order: `text_runs` always paint AFTER all `chrome`!
                // Only `UiLabel`s in `chrome` need to appear after `card_rect` fill, so let's
                // insert `card_rect` before the labels of this card.
                let _ = card_fill_idx;
                entry.chrome.insert(
                    0,
                    ConvDrawOp::RoundedBorder {
                        rect: card_rect,
                        color: pal.border,
                        radius: 8.0,
                        width: 1.0,
                    },
                );
                entry.chrome.insert(
                    0,
                    ConvDrawOp::Rounded {
                        rect: card_rect,
                        color: pal.card_bg,
                        radius: 8.0,
                    },
                );
                y = card_top + card_h + 4.0;
            }

            entry.contexts.push(ConvContextBox {
                rect: Rect::new(indent_x, row_start_y, (col_w - indent_x).max(80.0), y - row_start_y),
                descriptor: format!("tool_step\t{turn_id}\t{}", step.id),
            });

            y += 4.0;
        }

        // Left vertical rail line
        let rail_h = (y - rail_start_y).max(0.0);
        if rail_h > 2.0 {
            entry.chrome.push(ConvDrawOp::Rect {
                rect: Rect::new(2.0, rail_start_y, 1.5, rail_h),
                color: pal.rail,
            });
        }
    }

    entry.plain_text = plain;
    entry.char_count = char_cursor;
    entry.height = y.max(20.0);
}

#[allow(clippy::too_many_arguments)]
fn layout_code_section(
    entry: &mut ItemCacheEntry,
    frame: &mut Frame<'_>,
    x: f32,
    start_y: f32,
    w: f32,
    label: &str,
    code: &str,
    plain: &mut String,
    char_cursor: &mut usize,
    pal: &ConvPalette,
) -> f32 {
    let mut y = start_y;
    let lm = frame.metrics(FontKind::Ui, 10.5);
    entry.chrome.push(ConvDrawOp::UiLabel {
        x,
        baseline: y + lm.ascent,
        font: FontKind::Ui,
        faux: FAUX_BOLD,
        size: 10.5,
        text: label.into(),
        color: pal.text_dim,
        hover_rect: None,
        hover_color: None,
        only_on_hover_rect: None,
        clip: None,
    });
    y += lm.ascent + lm.descent + 4.0;

    let code_pad = 8.0;
    let code_font = 11.5;
    let cm = frame.metrics(FontKind::Mono, code_font);
    let line_h = (cm.ascent + cm.descent + 2.5).ceil();
    let wrapped = wrap_text(
        frame,
        FontKind::Mono,
        FAUX_NONE,
        code_font,
        code,
        (w - code_pad * 2.0).max(60.0),
    );
    let box_h = (wrapped.len().max(1) as f32 * line_h + code_pad * 2.0).max(24.0);
    let box_rect = Rect::new(x, y, w, box_h);
    entry.chrome.push(ConvDrawOp::Rounded {
        rect: box_rect,
        color: pal.code_bg,
        radius: 6.0,
    });

    let mut cy = y + code_pad;
    for line in &wrapped {
        plain.push('\n');
        *char_cursor += 1;
        entry.text_runs.push(ConvTextRun {
            x: x + code_pad,
            baseline: cy + cm.ascent,
            font: FontKind::Mono,
            faux: FAUX_NONE,
            size: code_font,
            color: pal.text_primary,
            hover_rect: None,
            hover_color: None,
            text: line.text.as_str().into(),
            char_start: *char_cursor,
            advances: line.advances.as_slice().into(),
            clip: Some(box_rect),
            strikethrough: false,
            strike_color: pal.text_dim,
        });
        plain.push_str(&line.text);
        *char_cursor += line.advances.len();
        cy += line_h;
    }

    y + box_h
}

#[allow(clippy::too_many_arguments)]
fn layout_changed_files_card(
    entry: &mut ItemCacheEntry,
    frame: &mut Frame<'_>,
    col_w: f32,
    turn_id: &str,
    title: &str,
    additions: u32,
    deletions: u32,
    view_diff_label: &str,
    footer_toggle_label: &str,
    files: &[ConvChangedFile],
    pal: &ConvPalette,
) {
    let mut plain = String::new();
    let mut char_cursor = 0usize;

    // Match the legacy SwiftUI `CodexChangedFilesCard` geometry and visual tokens.
    let header_h = 38.0;
    let row_h = 30.0;
    let has_footer = !footer_toggle_label.is_empty();
    let footer_h = if has_footer { 29.0 } else { 0.0 };
    let row_dividers_h = files.len().saturating_sub(1) as f32;
    let footer_divider_h = if has_footer { 1.0 } else { 0.0 };
    let total_h =
        header_h + 1.0 + (files.len() as f32) * row_h + row_dividers_h + footer_divider_h + footer_h;
    let card_rect = Rect::new(0.0, 0.0, col_w, total_h);
    let inner_divider_color = scale_alpha(pal.border, 0.6);

    // Card base + top-rounded header bar + full-width header divider
    entry.chrome.push(ConvDrawOp::Rounded {
        rect: card_rect,
        color: pal.card_bg,
        radius: 10.0,
    });
    entry.chrome.push(ConvDrawOp::RoundedCorners {
        rect: Rect::new(0.0, 0.0, col_w, header_h),
        color: pal.card_header_bg,
        radii: [10.0, 10.0, 0.0, 0.0],
    });
    entry.chrome.push(ConvDrawOp::Rect {
        rect: Rect::new(0.0, header_h, col_w, 1.0),
        color: pal.border,
    });

    // Header title + stats + View diff button
    let hm = frame.metrics(FontKind::Ui, 12.0);
    let h_base = (header_h + hm.ascent - hm.descent) * 0.5;
    let title_adv = measure_char_advances(frame, FontKind::Ui, FAUX_BOLD, 12.0, title);
    let title_w: f32 = title_adv.iter().sum();
    entry.text_runs.push(ConvTextRun {
        x: 12.0,
        baseline: h_base,
        font: FontKind::Ui,
        faux: FAUX_BOLD,
        size: 12.0,
        color: pal.text_primary,
        hover_rect: None,
        hover_color: None,
        text: title.into(),
        char_start: char_cursor,
        advances: title_adv.into_boxed_slice(),
        clip: None,
        strikethrough: false,
        strike_color: pal.text_dim,
    });
    plain.push_str(title);
    char_cursor += title.chars().count();

    let stat_m = frame.metrics(FontKind::Mono, 11.0);
    let stat_base = (header_h + stat_m.ascent - stat_m.descent) * 0.5;
    let add_str = format!("+{additions}");
    let del_str = format!("\u{2212}{deletions}");
    let add_w = frame.measure_faux(FontKind::Mono, FAUX_BOLD, 11.0, &add_str);
    entry.chrome.push(ConvDrawOp::UiLabel {
        x: 12.0 + title_w + 8.0,
        baseline: stat_base,
        font: FontKind::Mono,
        faux: FAUX_BOLD,
        size: 11.0,
        text: add_str.into(),
        color: pal.diff_added,
        hover_rect: None,
        hover_color: None,
        only_on_hover_rect: None,
        clip: None,
    });
    entry.chrome.push(ConvDrawOp::UiLabel {
        x: 12.0 + title_w + 8.0 + add_w + 4.0,
        baseline: stat_base,
        font: FontKind::Mono,
        faux: FAUX_BOLD,
        size: 11.0,
        text: del_str.into(),
        color: pal.diff_deleted,
        hover_rect: None,
        hover_color: None,
        only_on_hover_rect: None,
        clip: None,
    });

    if !view_diff_label.is_empty() && !files.is_empty() {
        let vw = frame.measure_faux(FontKind::Ui, FAUX_BOLD, 11.5, view_diff_label);
        let arrow_size = 6.5;
        let btn_w = 8.0 + vw + 4.0 + arrow_size + 8.0;
        let btn_h = 21.0;
        let btn = Rect::new(col_w - btn_w - 12.0, (header_h - btn_h) * 0.5, btn_w, btn_h);
        entry.chrome.push(ConvDrawOp::Rounded {
            rect: btn,
            color: pal.hover_bg,
            radius: 6.0,
        });
        let vm = frame.metrics(FontKind::Ui, 11.5);
        entry.chrome.push(ConvDrawOp::UiLabel {
            x: btn.x + 8.0,
            baseline: btn.y + (btn.h + vm.ascent - vm.descent) * 0.5,
            font: FontKind::Ui,
            faux: FAUX_BOLD,
            size: 11.5,
            text: view_diff_label.into(),
            color: pal.text_secondary,
            hover_rect: Some(btn),
            hover_color: Some(pal.text_primary),
            only_on_hover_rect: None,
            clip: None,
        });
        entry.chrome.push(ConvDrawOp::StrokeIcon {
            strokes: arrow_up_right_icon(
                btn.x + 8.0 + vw + 4.0,
                btn.y + (btn.h - arrow_size) * 0.5,
            ),
            width: 1.3,
            color: pal.text_secondary,
            hover_rect: Some(btn),
            hover_color: Some(pal.text_primary),
            only_on_hover_rect: None,
        });
        entry.hits.push(ConvHitBox {
            rect: btn,
            action: ConvHitAction::OpenDiff {
                turn_id: turn_id.to_owned(),
                diff_id: files[0].diff_id.clone(),
            },
            allows_drag_select: false,
        });
    }

    // File rows
    let mut y = header_h + 1.0;
    for (idx, file) in files.iter().enumerate() {
        if idx > 0 {
            entry.chrome.push(ConvDrawOp::Rect {
                rect: Rect::new(34.0, y, (col_w - 34.0).max(0.0), 1.0),
                color: inner_divider_color,
            });
            y += 1.0;
        }
        let has_preview = !file.preview_path.is_empty();
        let preview_w = if has_preview { 30.0 } else { 0.0 };
        let row_rect = Rect::new(0.0, y, col_w, row_h);
        let main_rect = Rect::new(0.0, y, (col_w - preview_w).max(80.0), row_h);
        let is_bottom_row = !has_footer && idx + 1 == files.len();

        entry.chrome.push(ConvDrawOp::HoverFill {
            hit_rect: row_rect,
            draw_rect: row_rect,
            color: pal.hover_bg,
            radii: if is_bottom_row {
                [0.0, 0.0, 10.0, 10.0]
            } else {
                [0.0; 4]
            },
        });

        // Bare Winc file-type glyph (matches `WincFileTypeIcon`: 16x16 slot, no pill background)
        let icon_slot = Rect::new(12.0, y + (row_h - 16.0) * 0.5, 16.0, 16.0);
        let badge_color = Color::hex(file.badge_rgb);
        if let Some(sym) = file.ext_badge.strip_prefix("sym:") {
            entry.chrome.push(ConvDrawOp::StrokeIcon {
                strokes: file_type_symbol_icon(sym, icon_slot.x + 8.0, icon_slot.y + 8.0),
                width: 1.15,
                color: badge_color,
                hover_rect: None,
                hover_color: None,
                only_on_hover_rect: None,
            });
        } else if !file.ext_badge.is_empty() {
            let badge_size = if file.ext_badge.chars().count() >= 3 {
                7.5
            } else {
                8.5
            };
            let bm = frame.metrics(FontKind::Ui, badge_size);
            let bw = frame.measure_faux(FontKind::Ui, FAUX_BOLD, badge_size, &file.ext_badge);
            entry.chrome.push(ConvDrawOp::UiLabel {
                x: icon_slot.x + (icon_slot.w - bw) * 0.5,
                baseline: icon_slot.y + (icon_slot.h + bm.ascent - bm.descent) * 0.5,
                font: FontKind::Ui,
                faux: FAUX_BOLD,
                size: badge_size,
                text: file.ext_badge.as_str().into(),
                color: badge_color,
                hover_rect: None,
                hover_color: None,
                only_on_hover_rect: None,
                clip: Some(icon_slot),
            });
        }

        // Right-side diff stats (+A -D / Deleted pill)
        let mut right_x = if has_preview {
            col_w - 38.0
        } else {
            col_w - 12.0
        };
        let sm = frame.metrics(FontKind::Mono, 11.0);
        let s_base = y + (row_h + sm.ascent - sm.descent) * 0.5;
        if file.deletions > 0 {
            let ds = format!("\u{2212}{}", file.deletions);
            let dw = frame.measure_faux(FontKind::Mono, FAUX_BOLD, 11.0, &ds);
            right_x -= dw;
            entry.chrome.push(ConvDrawOp::UiLabel {
                x: right_x,
                baseline: s_base,
                font: FontKind::Mono,
                faux: FAUX_BOLD,
                size: 11.0,
                text: ds.into(),
                color: pal.diff_deleted,
                hover_rect: None,
                hover_color: None,
                only_on_hover_rect: None,
                clip: None,
            });
            right_x -= 5.0;
        }
        if file.additions > 0 {
            let as_ = format!("+{}", file.additions);
            let aw = frame.measure_faux(FontKind::Mono, FAUX_BOLD, 11.0, &as_);
            right_x -= aw;
            entry.chrome.push(ConvDrawOp::UiLabel {
                x: right_x,
                baseline: s_base,
                font: FontKind::Mono,
                faux: FAUX_BOLD,
                size: 11.0,
                text: as_.into(),
                color: pal.diff_added,
                hover_rect: None,
                hover_color: None,
                only_on_hover_rect: None,
                clip: None,
            });
            right_x -= 5.0;
        }
        if file.is_deleted && !file.deleted_label.is_empty() {
            let dm = frame.metrics(FontKind::Ui, 10.0);
            let dw =
                frame.measure_faux(FontKind::Ui, FAUX_BOLD, 10.0, &file.deleted_label) + 10.0;
            right_x -= dw;
            let pill = Rect::new(right_x, y + (row_h - 16.0) * 0.5, dw, 16.0);
            entry.chrome.push(ConvDrawOp::Rounded {
                rect: pill,
                color: pal.diff_deleted.alpha(0.14),
                radius: 8.0,
            });
            entry.chrome.push(ConvDrawOp::UiLabel {
                x: pill.x + 5.0,
                baseline: pill.y + (pill.h + dm.ascent - dm.descent) * 0.5,
                font: FontKind::Ui,
                faux: FAUX_BOLD,
                size: 10.0,
                text: file.deleted_label.as_str().into(),
                color: pal.diff_deleted,
                hover_rect: None,
                hover_color: None,
                only_on_hover_rect: None,
                clip: None,
            });
            right_x -= 5.0;
        }

        // File name + parent directory (selectable!)
        let name_x = 36.0;
        let name_max_w = (right_x - name_x - 8.0).max(40.0);
        let nm = frame.metrics(FontKind::Ui, 12.0);
        let (disp_name, name_adv, name_w) = truncate_tail_line(
            frame,
            FontKind::Ui,
            FAUX_BOLD,
            12.0,
            &file.file_name,
            name_max_w,
        );
        plain.push('\n');
        char_cursor += 1;
        entry.text_runs.push(ConvTextRun {
            x: name_x,
            baseline: y + (row_h + nm.ascent - nm.descent) * 0.5,
            font: FontKind::Ui,
            faux: FAUX_BOLD,
            size: 12.0,
            color: if file.is_deleted {
                pal.text_secondary
            } else {
                pal.text_primary
            },
            hover_rect: None,
            hover_color: None,
            text: disp_name.as_str().into(),
            char_start: char_cursor,
            advances: name_adv.into_boxed_slice(),
            clip: Some(Rect::new(name_x, y, name_max_w + 2.0, row_h)),
            strikethrough: file.is_deleted,
            strike_color: pal.text_dim,
        });
        plain.push_str(&disp_name);
        char_cursor += disp_name.chars().count();

        if !file.parent_dir.is_empty() {
            let dir_x = name_x + name_w + 8.0;
            let dir_max_w = (right_x - dir_x - 8.0).max(0.0);
            if dir_max_w > 24.0 {
                let dm = frame.metrics(FontKind::Ui, 11.0);
                let (disp_dir, dir_adv, _) = truncate_head_line(
                    frame,
                    FontKind::Ui,
                    FAUX_NONE,
                    11.0,
                    &file.parent_dir,
                    dir_max_w,
                );
                plain.push(' ');
                char_cursor += 1;
                entry.text_runs.push(ConvTextRun {
                    x: dir_x,
                    baseline: y + (row_h + dm.ascent - dm.descent) * 0.5,
                    font: FontKind::Ui,
                    faux: FAUX_NONE,
                    size: 11.0,
                    color: pal.text_dim,
                    hover_rect: None,
                    hover_color: None,
                    text: disp_dir.as_str().into(),
                    char_start: char_cursor,
                    advances: dir_adv.into_boxed_slice(),
                    clip: Some(Rect::new(dir_x, y, dir_max_w + 2.0, row_h)),
                    strikethrough: false,
                    strike_color: pal.text_dim,
                });
                plain.push_str(&disp_dir);
                char_cursor += disp_dir.chars().count();
            }
        }

        entry.hits.push(ConvHitBox {
            rect: main_rect,
            action: ConvHitAction::OpenDiff {
                turn_id: turn_id.to_owned(),
                diff_id: file.diff_id.clone(),
            },
            allows_drag_select: true,
        });

        if has_preview {
            let p_rect = Rect::new(main_rect.right(), y, preview_w, row_h);
            let icon_size = 10.5;
            entry.chrome.push(ConvDrawOp::StrokeIcon {
                strokes: arrow_up_right_square_icon(
                    col_w - 12.0 - icon_size,
                    y + (row_h - icon_size) * 0.5,
                    icon_size,
                ),
                width: 1.1,
                color: scale_alpha(pal.text_dim, 0.5),
                hover_rect: Some(row_rect),
                hover_color: Some(pal.text_primary),
                only_on_hover_rect: None,
            });
            entry.hits.push(ConvHitBox {
                rect: p_rect,
                action: ConvHitAction::OpenFile {
                    path: file.preview_path.clone(),
                },
                allows_drag_select: false,
            });
        }

        entry.contexts.push(ConvContextBox {
            rect: row_rect,
            descriptor: format!("diff_file\t{turn_id}\t{}", file.diff_id),
        });
        y += row_h;
    }

    if has_footer {
        entry.chrome.push(ConvDrawOp::Rect {
            rect: Rect::new(0.0, y, col_w, 1.0),
            color: inner_divider_color,
        });
        y += 1.0;
        let f_rect = Rect::new(0.0, y, col_w, footer_h);
        entry.chrome.push(ConvDrawOp::HoverFill {
            hit_rect: f_rect,
            draw_rect: f_rect,
            color: pal.hover_bg,
            radii: [0.0, 0.0, 10.0, 10.0],
        });
        let fm = frame.metrics(FontKind::Ui, 11.5);
        entry.chrome.push(ConvDrawOp::UiLabel {
            x: 12.0,
            baseline: y + (footer_h + fm.ascent - fm.descent) * 0.5,
            font: FontKind::Ui,
            faux: FAUX_BOLD,
            size: 11.5,
            text: footer_toggle_label.into(),
            color: pal.text_secondary,
            hover_rect: Some(f_rect),
            hover_color: Some(pal.text_primary),
            only_on_hover_rect: None,
            clip: None,
        });
        entry.hits.push(ConvHitBox {
            rect: f_rect,
            action: ConvHitAction::ToggleDiffCard {
                turn_id: turn_id.to_owned(),
            },
            allows_drag_select: false,
        });
    }

    // Card outer border painted last on chrome
    entry.chrome.push(ConvDrawOp::RoundedBorder {
        rect: card_rect,
        color: pal.border,
        radius: 10.0,
        width: 1.0,
    });

    entry.plain_text = plain;
    entry.char_count = char_cursor;
    entry.height = total_h;
}

#[allow(clippy::too_many_arguments)]
fn layout_subagents_card(
    entry: &mut ItemCacheEntry,
    frame: &mut Frame<'_>,
    col_w: f32,
    turn_id: &str,
    title: &str,
    running_label: &str,
    files_summary: &str,
    additions: u32,
    deletions: u32,
    has_diff_stats: bool,
    view_diff_label: &str,
    footer_toggle_label: &str,
    runs: &[ConvSubagentRun],
    pal: &ConvPalette,
) {
    let mut plain = String::new();
    let mut char_cursor = 0usize;

    let header_h = 38.0;
    let row_h = 32.0;
    let has_footer = !footer_toggle_label.is_empty();
    let footer_h = if has_footer { 29.0 } else { 0.0 };
    let row_dividers_h = runs.len().saturating_sub(1) as f32;
    let footer_divider_h = if has_footer { 1.0 } else { 0.0 };
    let total_h =
        header_h + 1.0 + (runs.len() as f32) * row_h + row_dividers_h + footer_divider_h + footer_h;
    let card_rect = Rect::new(0.0, 0.0, col_w, total_h);
    let inner_divider_color = scale_alpha(pal.border, 0.6);

    entry.chrome.push(ConvDrawOp::Rounded {
        rect: card_rect,
        color: pal.card_bg,
        radius: 10.0,
    });
    entry.chrome.push(ConvDrawOp::RoundedCorners {
        rect: Rect::new(0.0, 0.0, col_w, header_h),
        color: pal.card_header_bg,
        radii: [10.0, 10.0, 0.0, 0.0],
    });
    entry.chrome.push(ConvDrawOp::Rect {
        rect: Rect::new(0.0, header_h, col_w, 1.0),
        color: pal.border,
    });

    // Header right-side View diff button (when any subagent edited files)
    let mut header_right_limit = col_w - 12.0;
    if has_diff_stats && !view_diff_label.is_empty() && !runs.is_empty() {
        let vw = frame.measure_faux(FontKind::Ui, FAUX_BOLD, 11.5, view_diff_label);
        let arrow_size = 6.5;
        let btn_w = 8.0 + vw + 4.0 + arrow_size + 8.0;
        let btn_h = 21.0;
        let btn = Rect::new(col_w - btn_w - 12.0, (header_h - btn_h) * 0.5, btn_w, btn_h);
        header_right_limit = btn.x - 8.0;
        entry.chrome.push(ConvDrawOp::Rounded {
            rect: btn,
            color: pal.hover_bg,
            radius: 6.0,
        });
        let vm = frame.metrics(FontKind::Ui, 11.5);
        entry.chrome.push(ConvDrawOp::UiLabel {
            x: btn.x + 8.0,
            baseline: btn.y + (btn.h + vm.ascent - vm.descent) * 0.5,
            font: FontKind::Ui,
            faux: FAUX_BOLD,
            size: 11.5,
            text: view_diff_label.into(),
            color: pal.text_secondary,
            hover_rect: Some(btn),
            hover_color: Some(pal.text_primary),
            only_on_hover_rect: None,
            clip: None,
        });
        entry.chrome.push(ConvDrawOp::StrokeIcon {
            strokes: arrow_up_right_icon(
                btn.x + 8.0 + vw + 4.0,
                btn.y + (btn.h - arrow_size) * 0.5,
            ),
            width: 1.3,
            color: pal.text_secondary,
            hover_rect: Some(btn),
            hover_color: Some(pal.text_primary),
            only_on_hover_rect: None,
        });
        entry.hits.push(ConvHitBox {
            rect: btn,
            action: ConvHitAction::OpenTurnSubagentsDiff {
                turn_id: turn_id.to_owned(),
            },
            allows_drag_select: false,
        });
    }

    // Header title + running badge + aggregated diff stats
    let hm = frame.metrics(FontKind::Ui, 12.0);
    let h_base = (header_h + hm.ascent - hm.descent) * 0.5;
    let title_adv = measure_char_advances(frame, FontKind::Ui, FAUX_BOLD, 12.0, title);
    let title_w: f32 = title_adv.iter().sum();
    entry.text_runs.push(ConvTextRun {
        x: 12.0,
        baseline: h_base,
        font: FontKind::Ui,
        faux: FAUX_BOLD,
        size: 12.0,
        color: pal.text_primary,
        hover_rect: None,
        hover_color: None,
        text: title.into(),
        char_start: char_cursor,
        advances: title_adv.into_boxed_slice(),
        clip: Some(Rect::new(12.0, 0.0, (header_right_limit - 12.0).max(20.0), header_h)),
        strikethrough: false,
        strike_color: pal.text_dim,
    });
    plain.push_str(title);
    char_cursor += title.chars().count();

    let mut hx = 12.0 + title_w + 8.0;
    if !running_label.is_empty() {
        let rm = frame.metrics(FontKind::Ui, 10.0);
        let rw = frame.measure_faux(FontKind::Ui, FAUX_BOLD, 10.0, running_label) + 10.0;
        if hx + rw <= header_right_limit {
            let pill = Rect::new(hx, (header_h - 17.0) * 0.5, rw, 17.0);
            entry.chrome.push(ConvDrawOp::Rounded {
                rect: pill,
                color: pal.waiting_dot.alpha(0.16),
                radius: 8.5,
            });
            entry.chrome.push(ConvDrawOp::UiLabel {
                x: pill.x + 5.0,
                baseline: pill.y + (pill.h + rm.ascent - rm.descent) * 0.5,
                font: FontKind::Ui,
                faux: FAUX_BOLD,
                size: 10.0,
                text: running_label.into(),
                color: pal.waiting_dot,
                hover_rect: None,
                hover_color: None,
                only_on_hover_rect: None,
                clip: None,
            });
            hx += rw + 8.0;
        }
    }

    if has_diff_stats {
        if !files_summary.is_empty() {
            let fm = frame.metrics(FontKind::Ui, 11.0);
            let fw = frame.measure_faux(FontKind::Ui, FAUX_NONE, 11.0, files_summary);
            if hx + fw <= header_right_limit {
                entry.chrome.push(ConvDrawOp::UiLabel {
                    x: hx,
                    baseline: (header_h + fm.ascent - fm.descent) * 0.5,
                    font: FontKind::Ui,
                    faux: FAUX_NONE,
                    size: 11.0,
                    text: files_summary.into(),
                    color: pal.text_secondary,
                    hover_rect: None,
                    hover_color: None,
                    only_on_hover_rect: None,
                    clip: None,
                });
                hx += fw + 6.0;
            }
        }
        if additions > 0 || deletions > 0 {
            let sm = frame.metrics(FontKind::Mono, 11.0);
            let stat_base = (header_h + sm.ascent - sm.descent) * 0.5;
            let add_str = format!("+{additions}");
            let del_str = format!("\u{2212}{deletions}");
            let add_w = frame.measure_faux(FontKind::Mono, FAUX_BOLD, 11.0, &add_str);
            let del_w = frame.measure_faux(FontKind::Mono, FAUX_BOLD, 11.0, &del_str);
            if hx + add_w + 4.0 + del_w <= header_right_limit {
                entry.chrome.push(ConvDrawOp::UiLabel {
                    x: hx,
                    baseline: stat_base,
                    font: FontKind::Mono,
                    faux: FAUX_BOLD,
                    size: 11.0,
                    text: add_str.into(),
                    color: pal.diff_added,
                    hover_rect: None,
                    hover_color: None,
                    only_on_hover_rect: None,
                    clip: None,
                });
                entry.chrome.push(ConvDrawOp::UiLabel {
                    x: hx + add_w + 4.0,
                    baseline: stat_base,
                    font: FontKind::Mono,
                    faux: FAUX_BOLD,
                    size: 11.0,
                    text: del_str.into(),
                    color: pal.diff_deleted,
                    hover_rect: None,
                    hover_color: None,
                    only_on_hover_rect: None,
                    clip: None,
                });
            }
        }
    }

    // Subagent execution rows
    let mut y = header_h + 1.0;
    for (idx, run) in runs.iter().enumerate() {
        if idx > 0 {
            entry.chrome.push(ConvDrawOp::Rect {
                rect: Rect::new(32.0, y, (col_w - 32.0).max(0.0), 1.0),
                color: inner_divider_color,
            });
            y += 1.0;
        }
        let row_rect = Rect::new(0.0, y, col_w, row_h);
        let is_bottom_row = !has_footer && idx + 1 == runs.len();
        if run.can_open {
            entry.chrome.push(ConvDrawOp::HoverFill {
                hit_rect: row_rect,
                draw_rect: row_rect,
                color: pal.hover_bg,
                radii: if is_bottom_row {
                    [0.0, 0.0, 10.0, 10.0]
                } else {
                    [0.0; 4]
                },
            });
        }

        // Status indicator centered at x=19
        let dot_cx = 19.0;
        let dot_cy = y + row_h * 0.5;
        match run.status {
            1 => {
                entry.has_spinner = true;
                entry.chrome.push(ConvDrawOp::Spinner {
                    cx: dot_cx,
                    cy: dot_cy,
                    r: 4.0,
                    color: pal.text_primary,
                });
            }
            2 => {
                let r = 3.4;
                entry.chrome.push(ConvDrawOp::RoundedBorder {
                    rect: Rect::new(dot_cx - r, dot_cy - r, r * 2.0, r * 2.0),
                    color: pal.waiting_dot,
                    radius: r,
                    width: 1.25,
                });
            }
            3 => {
                entry.chrome.push(ConvDrawOp::CircleFill {
                    cx: dot_cx,
                    cy: dot_cy,
                    r: 3.4,
                    color: pal.diff_deleted,
                });
            }
            _ => {
                let r = 3.3;
                entry.chrome.push(ConvDrawOp::RoundedBorder {
                    rect: Rect::new(dot_cx - r, dot_cy - r, r * 2.0, r * 2.0),
                    color: pal.text_secondary,
                    radius: r,
                    width: 1.25,
                });
            }
        }

        // Right-side elements laid out right-to-left: jump arrow, duration, clickable diff pill
        let mut right_x = col_w - 12.0;

        if run.can_open {
            let arrow_size = 6.5;
            let ax = right_x - arrow_size;
            let ay = y + (row_h - arrow_size) * 0.5;
            entry.chrome.push(ConvDrawOp::StrokeIcon {
                strokes: arrow_up_right_icon(ax, ay),
                width: 1.25,
                color: pal.text_dim,
                hover_rect: Some(row_rect),
                hover_color: Some(pal.text_primary),
                only_on_hover_rect: None,
            });
            right_x = ax - 8.0;
        }

        if !run.duration.is_empty() {
            let dm = frame.metrics(FontKind::Mono, 10.5);
            let dw = frame.measure_faux(FontKind::Mono, FAUX_NONE, 10.5, &run.duration);
            right_x -= dw;
            entry.chrome.push(ConvDrawOp::UiLabel {
                x: right_x,
                baseline: y + (row_h + dm.ascent - dm.descent) * 0.5,
                font: FontKind::Mono,
                faux: FAUX_NONE,
                size: 10.5,
                text: run.duration.as_str().into(),
                color: if run.status == 1 {
                    pal.text_primary
                } else {
                    pal.text_dim
                },
                hover_rect: None,
                hover_color: None,
                only_on_hover_rect: None,
                clip: None,
            });
            right_x -= 8.0;
        }

        let mut diff_pill_rect: Option<Rect> = None;
        let run_has_diff = run.file_count > 0 || run.additions > 0 || run.deletions > 0;
        if run_has_diff {
            let sm = frame.metrics(FontKind::Mono, 10.5);
            let add_str = (run.additions > 0).then(|| format!("+{}", run.additions));
            let del_str = (run.deletions > 0).then(|| format!("\u{2212}{}", run.deletions));
            let files_str = (!run.files_label.is_empty()).then_some(run.files_label.as_str());

            let mut content_w = 0.0f32;
            let mut sep_count = 0usize;
            let files_w = files_str.map_or(0.0, |s| {
                sep_count += 1;
                frame.measure_faux(FontKind::Ui, FAUX_NONE, 10.5, s)
            });
            let add_w = add_str.as_deref().map_or(0.0, |s| {
                sep_count += 1;
                frame.measure_faux(FontKind::Mono, FAUX_BOLD, 10.5, s)
            });
            let del_w = del_str.as_deref().map_or(0.0, |s| {
                sep_count += 1;
                frame.measure_faux(FontKind::Mono, FAUX_BOLD, 10.5, s)
            });
            content_w += files_w + add_w + del_w + (sep_count.saturating_sub(1) as f32) * 5.0;

            let pill_w = content_w + 12.0;
            let pill_h = 20.0;
            let pill_x = right_x - pill_w;
            if pill_x > 160.0 {
                let pill = Rect::new(pill_x, y + (row_h - pill_h) * 0.5, pill_w, pill_h);
                diff_pill_rect = Some(pill);
                entry.chrome.push(ConvDrawOp::HoverFill {
                    hit_rect: pill,
                    draw_rect: pill,
                    color: pal.hover_bg,
                    radii: [5.0; 4],
                });
                entry.chrome.push(ConvDrawOp::RoundedBorder {
                    rect: pill,
                    color: scale_alpha(pal.border, 0.9),
                    radius: 5.0,
                    width: 1.0,
                });

                let mut px = pill.x + 6.0;
                if let Some(fs) = files_str {
                    let fm = frame.metrics(FontKind::Ui, 10.5);
                    entry.chrome.push(ConvDrawOp::UiLabel {
                        x: px,
                        baseline: pill.y + (pill.h + fm.ascent - fm.descent) * 0.5,
                        font: FontKind::Ui,
                        faux: FAUX_NONE,
                        size: 10.5,
                        text: fs.into(),
                        color: pal.text_secondary,
                        hover_rect: Some(pill),
                        hover_color: Some(pal.text_primary),
                        only_on_hover_rect: None,
                        clip: None,
                    });
                    px += files_w + 5.0;
                }
                if let Some(as_) = add_str {
                    entry.chrome.push(ConvDrawOp::UiLabel {
                        x: px,
                        baseline: pill.y + (pill.h + sm.ascent - sm.descent) * 0.5,
                        font: FontKind::Mono,
                        faux: FAUX_BOLD,
                        size: 10.5,
                        text: as_.into(),
                        color: pal.diff_added,
                        hover_rect: None,
                        hover_color: None,
                        only_on_hover_rect: None,
                        clip: None,
                    });
                    px += add_w + 5.0;
                }
                if let Some(ds) = del_str {
                    entry.chrome.push(ConvDrawOp::UiLabel {
                        x: px,
                        baseline: pill.y + (pill.h + sm.ascent - sm.descent) * 0.5,
                        font: FontKind::Mono,
                        faux: FAUX_BOLD,
                        size: 10.5,
                        text: ds.into(),
                        color: pal.diff_deleted,
                        hover_rect: None,
                        hover_color: None,
                        only_on_hover_rect: None,
                        clip: None,
                    });
                }

                right_x = pill_x - 8.0;
            }
        }

        // Left/middle selectable text: subagent display name + task description
        let name_x = 32.0;
        let avail_w = (right_x - name_x - 6.0).max(40.0);
        let has_desc = !run.description.is_empty();
        let name_max_w = if has_desc {
            (avail_w * 0.44).clamp(72.0, 188.0).min(avail_w)
        } else {
            avail_w
        };
        let nm = frame.metrics(FontKind::Mono, 11.5);
        let (disp_name, name_adv, name_w) = truncate_tail_line(
            frame,
            FontKind::Mono,
            FAUX_BOLD,
            11.5,
            &run.display_name,
            name_max_w,
        );
        plain.push('\n');
        char_cursor += 1;
        entry.text_runs.push(ConvTextRun {
            x: name_x,
            baseline: y + (row_h + nm.ascent - nm.descent) * 0.5,
            font: FontKind::Mono,
            faux: FAUX_BOLD,
            size: 11.5,
            color: pal.text_primary,
            hover_rect: None,
            hover_color: None,
            text: disp_name.as_str().into(),
            char_start: char_cursor,
            advances: name_adv.into_boxed_slice(),
            clip: Some(Rect::new(name_x, y, name_max_w + 2.0, row_h)),
            strikethrough: false,
            strike_color: pal.text_dim,
        });
        plain.push_str(&disp_name);
        char_cursor += disp_name.chars().count();

        if has_desc {
            let desc_x = name_x + name_w + 8.0;
            let desc_max_w = (right_x - desc_x - 6.0).max(0.0);
            if desc_max_w > 24.0 {
                let dsm = frame.metrics(FontKind::Ui, 11.5);
                let (disp_desc, desc_adv, _) = truncate_tail_line(
                    frame,
                    FontKind::Ui,
                    FAUX_NONE,
                    11.5,
                    &run.description,
                    desc_max_w,
                );
                plain.push(' ');
                char_cursor += 1;
                entry.text_runs.push(ConvTextRun {
                    x: desc_x,
                    baseline: y + (row_h + dsm.ascent - dsm.descent) * 0.5,
                    font: FontKind::Ui,
                    faux: FAUX_NONE,
                    size: 11.5,
                    color: if run.status == 1 {
                        pal.text_primary
                    } else {
                        pal.text_secondary
                    },
                    hover_rect: None,
                    hover_color: None,
                    text: disp_desc.as_str().into(),
                    char_start: char_cursor,
                    advances: desc_adv.into_boxed_slice(),
                    clip: Some(Rect::new(desc_x, y, desc_max_w + 2.0, row_h)),
                    strikethrough: false,
                    strike_color: pal.text_dim,
                });
                plain.push_str(&disp_desc);
                char_cursor += disp_desc.chars().count();
            }
        }

        // Hit boxes: `hit_at` iterates in reverse, so push `row_rect` first and
        // `diff_pill_rect` last so clicking the diff pill takes priority.
        if run.can_open {
            entry.hits.push(ConvHitBox {
                rect: row_rect,
                action: ConvHitAction::OpenSubagent {
                    turn_id: turn_id.to_owned(),
                    subagent_id: run.subagent_id.clone(),
                },
                allows_drag_select: true,
            });
        }
        if let Some(pill) = diff_pill_rect {
            entry.hits.push(ConvHitBox {
                rect: pill,
                action: ConvHitAction::OpenSubagentDiff {
                    turn_id: turn_id.to_owned(),
                    subagent_id: run.subagent_id.clone(),
                },
                allows_drag_select: false,
            });
        }

        entry.contexts.push(ConvContextBox {
            rect: row_rect,
            descriptor: format!("subagent_run\t{turn_id}\t{}", run.subagent_id),
        });
        y += row_h;
    }

    if has_footer {
        entry.chrome.push(ConvDrawOp::Rect {
            rect: Rect::new(0.0, y, col_w, 1.0),
            color: inner_divider_color,
        });
        y += 1.0;
        let f_rect = Rect::new(0.0, y, col_w, footer_h);
        entry.chrome.push(ConvDrawOp::HoverFill {
            hit_rect: f_rect,
            draw_rect: f_rect,
            color: pal.hover_bg,
            radii: [0.0, 0.0, 10.0, 10.0],
        });
        let fm = frame.metrics(FontKind::Ui, 11.5);
        entry.chrome.push(ConvDrawOp::UiLabel {
            x: 12.0,
            baseline: y + (footer_h + fm.ascent - fm.descent) * 0.5,
            font: FontKind::Ui,
            faux: FAUX_BOLD,
            size: 11.5,
            text: footer_toggle_label.into(),
            color: pal.text_secondary,
            hover_rect: Some(f_rect),
            hover_color: Some(pal.text_primary),
            only_on_hover_rect: None,
            clip: None,
        });
        entry.hits.push(ConvHitBox {
            rect: f_rect,
            action: ConvHitAction::ToggleSubagentsCard {
                turn_id: turn_id.to_owned(),
            },
            allows_drag_select: false,
        });
    }

    entry.chrome.push(ConvDrawOp::RoundedBorder {
        rect: card_rect,
        color: pal.border,
        radius: 10.0,
        width: 1.0,
    });

    entry.plain_text = plain;
    entry.char_count = char_cursor;
    entry.height = total_h;
}

#[allow(clippy::too_many_arguments)]
fn layout_checklist_card(
    entry: &mut ItemCacheEntry,
    frame: &mut Frame<'_>,
    col_w: f32,
    turn_id: &str,
    count_label: &str,
    summary: &str,
    explanation: &str,
    progress: f32,
    tone: u8,
    is_running: bool,
    is_expanded: bool,
    steps: &[ConvChecklistStep],
    pal: &ConvPalette,
) {
    let mut plain = String::new();
    let mut char_cursor = 0usize;

    let accent = match tone {
        2 => pal.diff_added,
        3 => pal.waiting_dot,
        1 => pal.highlight_fg,
        _ => pal.text_secondary,
    };

    let header_h = 34.0;
    let header_rect = Rect::new(0.0, 0.0, col_w, header_h);
    let body_visible = is_expanded && !steps.is_empty();

    let exp_font = 11.0;
    let exp_m = frame.metrics(FontKind::Ui, exp_font);
    let exp_line_h = (exp_m.ascent + exp_m.descent + 2.5).ceil();
    let mut exp_lines = if body_visible && !explanation.is_empty() {
        wrap_text(
            frame,
            FontKind::Ui,
            FAUX_NONE,
            exp_font,
            explanation,
            (col_w - 24.0).max(80.0),
        )
    } else {
        Vec::new()
    };
    exp_lines.truncate(2);

    let step_font = 11.5;
    let step_m = frame.metrics(FontKind::Ui, step_font);
    let step_line_h = (step_m.ascent + step_m.descent + 3.0).ceil();
    let step_text_x = 31.0;
    let step_max_w = (col_w - step_text_x - 14.0).max(60.0);

    let mut wrapped_steps: Vec<Vec<WrappedLine>> = Vec::new();
    if body_visible {
        wrapped_steps.reserve(steps.len());
        for step in steps {
            let faux = if step.status == 1 { FAUX_BOLD } else { FAUX_NONE };
            let mut lines = wrap_text(frame, FontKind::Ui, faux, step_font, &step.title, step_max_w);
            if lines.is_empty() {
                lines.push(WrappedLine {
                    text: String::new(),
                    advances: Vec::new(),
                    width: 0.0,
                });
            }
            lines.truncate(2);
            wrapped_steps.push(lines);
        }
    }

    let mut body_h = 0.0f32;
    if body_visible {
        if !exp_lines.is_empty() {
            body_h += (exp_lines.len() as f32) * exp_line_h + 4.0;
        }
        for (idx, lines) in wrapped_steps.iter().enumerate() {
            let row_h = ((lines.len() as f32) * step_line_h + 2.0).max(20.0);
            body_h += row_h;
            if idx + 1 < wrapped_steps.len() {
                body_h += 3.0;
            }
        }
        body_h += 9.0;
    }

    let total_h = header_h + body_h;
    let card_rect = Rect::new(0.0, 0.0, col_w, total_h);

    entry.chrome.push(ConvDrawOp::Rounded {
        rect: card_rect,
        color: pal.card_bg,
        radius: 10.0,
    });
    entry.chrome.push(ConvDrawOp::HoverFill {
        hit_rect: header_rect,
        draw_rect: header_rect,
        color: pal.hover_bg,
        radii: if body_visible {
            [10.0, 10.0, 0.0, 0.0]
        } else {
            [10.0; 4]
        },
    });

    // Header leading status icon
    let icon_cx = 18.5;
    let icon_cy = header_h * 0.5;
    match tone {
        2 => {
            entry.chrome.push(ConvDrawOp::CircleFill {
                cx: icon_cx,
                cy: icon_cy,
                r: 5.8,
                color: accent,
            });
            entry.chrome.push(ConvDrawOp::StrokeIcon {
                strokes: checkmark_icon(icon_cx - 3.3, icon_cy - 3.1, 6.6),
                width: 1.45,
                color: pal.canvas_bg,
                hover_rect: None,
                hover_color: None,
                only_on_hover_rect: None,
            });
        }
        3 => {
            entry.chrome.push(ConvDrawOp::CircleFill {
                cx: icon_cx,
                cy: icon_cy,
                r: 5.8,
                color: accent,
            });
            entry.chrome.push(ConvDrawOp::StrokeIcon {
                strokes: alert_mark_icon(icon_cx, icon_cy),
                width: 1.4,
                color: pal.canvas_bg,
                hover_rect: None,
                hover_color: None,
                only_on_hover_rect: None,
            });
        }
        _ => {
            entry.chrome.push(ConvDrawOp::StrokeIcon {
                strokes: checklist_icon(icon_cx, icon_cy),
                width: 1.25,
                color: accent,
                hover_rect: None,
                hover_color: None,
                only_on_hover_rect: None,
            });
        }
    }

    // Header right-side chevron + progress bar
    let chevron_cx = col_w - 17.0;
    let chevron_cy = header_h * 0.5;
    entry.chrome.push(ConvDrawOp::StrokeIcon {
        strokes: chevron_icon(chevron_cx, chevron_cy, body_visible, 4.2),
        width: 1.35,
        color: pal.text_dim,
        hover_rect: Some(header_rect),
        hover_color: Some(pal.text_secondary),
        only_on_hover_rect: None,
    });

    let track_w = 36.0;
    let track_h = 4.0;
    let track_x = chevron_cx - 12.0 - track_w;
    let track_y = (header_h - track_h) * 0.5;
    let track_rect = Rect::new(track_x, track_y, track_w, track_h);
    entry.chrome.push(ConvDrawOp::Rounded {
        rect: track_rect,
        color: pal.border,
        radius: 2.0,
    });
    let clamped_progress = progress.clamp(0.0, 1.0);
    if clamped_progress > 0.0 {
        let fill_w = (track_w * clamped_progress).max(3.0).min(track_w);
        entry.chrome.push(ConvDrawOp::Rounded {
            rect: Rect::new(track_x, track_y, fill_w, track_h),
            color: accent,
            radius: 2.0,
        });
    }

    let header_right_limit = track_x - 10.0;

    // Header count label + optional summary
    let cm = frame.metrics(FontKind::Mono, 11.5);
    let count_base = (header_h + cm.ascent - cm.descent) * 0.5;
    let count_adv = measure_char_advances(frame, FontKind::Mono, FAUX_BOLD, 11.5, count_label);
    let count_w: f32 = count_adv.iter().sum();
    let count_x = 31.0;
    entry.text_runs.push(ConvTextRun {
        x: count_x,
        baseline: count_base,
        font: FontKind::Mono,
        faux: FAUX_BOLD,
        size: 11.5,
        color: accent,
        hover_rect: None,
        hover_color: None,
        text: count_label.into(),
        char_start: char_cursor,
        advances: count_adv.into_boxed_slice(),
        clip: Some(Rect::new(
            count_x,
            0.0,
            (header_right_limit - count_x).max(20.0),
            header_h,
        )),
        strikethrough: false,
        strike_color: pal.text_dim,
    });
    plain.push_str(count_label);
    char_cursor += count_label.chars().count();

    if !summary.is_empty() {
        let dot_x = count_x + count_w + 7.0;
        let sm = frame.metrics(FontKind::Ui, 11.5);
        let sum_base = (header_h + sm.ascent - sm.descent) * 0.5;
        let dot_w = frame.measure_faux(FontKind::Ui, FAUX_BOLD, 11.0, "·");
        if dot_x + dot_w + 18.0 < header_right_limit {
            entry.chrome.push(ConvDrawOp::UiLabel {
                x: dot_x,
                baseline: sum_base,
                font: FontKind::Ui,
                faux: FAUX_BOLD,
                size: 11.0,
                text: "·".into(),
                color: pal.text_dim,
                hover_rect: None,
                hover_color: None,
                only_on_hover_rect: None,
                clip: None,
            });
            let sum_x = dot_x + dot_w + 7.0;
            let sum_max_w = (header_right_limit - sum_x).max(20.0);
            let (disp_sum, sum_adv, _) =
                truncate_tail_line(frame, FontKind::Ui, FAUX_NONE, 11.5, summary, sum_max_w);
            plain.push_str(" · ");
            char_cursor += 3;
            entry.text_runs.push(ConvTextRun {
                x: sum_x,
                baseline: sum_base,
                font: FontKind::Ui,
                faux: FAUX_NONE,
                size: 11.5,
                color: pal.text_secondary,
                hover_rect: None,
                hover_color: None,
                text: disp_sum.as_str().into(),
                char_start: char_cursor,
                advances: sum_adv.into_boxed_slice(),
                clip: Some(Rect::new(sum_x, 0.0, sum_max_w + 2.0, header_h)),
                strikethrough: false,
                strike_color: pal.text_dim,
            });
            plain.push_str(&disp_sum);
            char_cursor += disp_sum.chars().count();
        }
    }

    entry.hits.push(ConvHitBox {
        rect: header_rect,
        action: ConvHitAction::ToggleChecklistCard {
            turn_id: turn_id.to_owned(),
        },
        allows_drag_select: false,
    });
    entry.contexts.push(ConvContextBox {
        rect: header_rect,
        descriptor: format!("checklist\t{turn_id}"),
    });

    if body_visible {
        let mut y = header_h;
        if !exp_lines.is_empty() {
            for line in &exp_lines {
                plain.push('\n');
                char_cursor += 1;
                entry.text_runs.push(ConvTextRun {
                    x: 12.0,
                    baseline: y + exp_m.ascent,
                    font: FontKind::Ui,
                    faux: FAUX_NONE,
                    size: exp_font,
                    color: pal.text_dim,
                    hover_rect: None,
                    hover_color: None,
                    text: line.text.as_str().into(),
                    char_start: char_cursor,
                    advances: line.advances.as_slice().into(),
                    clip: None,
                    strikethrough: false,
                    strike_color: pal.text_dim,
                });
                plain.push_str(&line.text);
                char_cursor += line.advances.len();
                y += exp_line_h;
            }
            y += 4.0;
        }

        for (step_idx, (step, lines)) in steps.iter().zip(wrapped_steps.iter()).enumerate() {
            let row_h = ((lines.len() as f32) * step_line_h + 2.0).max(20.0);
            let row_rect = Rect::new(0.0, y, col_w, row_h);
            let glyph_cx = 18.5;
            let glyph_cy = y + step_m.ascent * 0.72 + 2.0;

            match step.status {
                2 => {
                    entry.chrome.push(ConvDrawOp::StrokeIcon {
                        strokes: checkmark_icon(glyph_cx - 4.0, glyph_cy - 3.8, 8.0),
                        width: 1.5,
                        color: pal.diff_added,
                        hover_rect: None,
                        hover_color: None,
                        only_on_hover_rect: None,
                    });
                }
                1 => {
                    if is_running {
                        entry.has_spinner = true;
                        entry.chrome.push(ConvDrawOp::Spinner {
                            cx: glyph_cx,
                            cy: glyph_cy,
                            r: 4.2,
                            color: pal.highlight_fg,
                        });
                    } else {
                        entry.chrome.push(ConvDrawOp::CircleFill {
                            cx: glyph_cx,
                            cy: glyph_cy,
                            r: 3.1,
                            color: pal.highlight_fg,
                        });
                    }
                }
                3 => {
                    entry.chrome.push(ConvDrawOp::CircleFill {
                        cx: glyph_cx,
                        cy: glyph_cy,
                        r: 4.4,
                        color: pal.waiting_dot,
                    });
                    entry.chrome.push(ConvDrawOp::StrokeIcon {
                        strokes: alert_mark_icon(glyph_cx, glyph_cy),
                        width: 1.15,
                        color: pal.canvas_bg,
                        hover_rect: None,
                        hover_color: None,
                        only_on_hover_rect: None,
                    });
                }
                4 => {
                    entry.chrome.push(ConvDrawOp::StrokeIcon {
                        strokes: vec![Stroke::Line(glyph_cx - 3.4, glyph_cy, glyph_cx + 3.4, glyph_cy)],
                        width: 1.3,
                        color: pal.text_dim,
                        hover_rect: None,
                        hover_color: None,
                        only_on_hover_rect: None,
                    });
                }
                _ => {
                    entry.chrome.push(ConvDrawOp::StrokeIcon {
                        strokes: vec![Stroke::Circle(glyph_cx, glyph_cy, 3.4)],
                        width: 1.2,
                        color: pal.text_dim,
                        hover_rect: None,
                        hover_color: None,
                        only_on_hover_rect: None,
                    });
                }
            }

            let step_color = match step.status {
                1 => pal.text_primary,
                3 => pal.waiting_dot,
                4 => pal.text_dim,
                _ => pal.text_secondary,
            };
            let faux = if step.status == 1 { FAUX_BOLD } else { FAUX_NONE };
            let mut ly = y + 1.0;
            for line in lines {
                plain.push('\n');
                char_cursor += 1;
                entry.text_runs.push(ConvTextRun {
                    x: step_text_x,
                    baseline: ly + step_m.ascent,
                    font: FontKind::Ui,
                    faux,
                    size: step_font,
                    color: step_color,
                    hover_rect: None,
                    hover_color: None,
                    text: line.text.as_str().into(),
                    char_start: char_cursor,
                    advances: line.advances.as_slice().into(),
                    clip: None,
                    strikethrough: step.status == 4,
                    strike_color: pal.text_dim,
                });
                plain.push_str(&line.text);
                char_cursor += line.advances.len();
                ly += step_line_h;
            }

            entry.contexts.push(ConvContextBox {
                rect: row_rect,
                descriptor: format!("checklist_step\t{turn_id}\t{step_idx}"),
            });

            y += row_h + 3.0;
        }
    }

    entry.chrome.push(ConvDrawOp::RoundedBorder {
        rect: card_rect,
        color: pal.border,
        radius: 10.0,
        width: 1.0,
    });

    entry.plain_text = plain;
    entry.char_count = char_cursor;
    entry.height = total_h;
}

fn layout_status_row(
    entry: &mut ItemCacheEntry,
    frame: &mut Frame<'_>,
    col_w: f32,
    kind: u8,
    text: &str,
    pal: &ConvPalette,
) {
    let font_size = 12.0;
    let m = frame.metrics(FontKind::Ui, font_size);
    let h = (m.ascent + m.descent + 6.0).max(20.0);
    let mut x = 0.0f32;
    let color = match kind {
        0 => {
            entry.has_spinner = true;
            entry.chrome.push(ConvDrawOp::Spinner {
                cx: 6.0,
                cy: h * 0.5,
                r: 4.5,
                color: pal.text_secondary,
            });
            x = 18.0;
            pal.text_secondary
        }
        1 => {
            entry.chrome.push(ConvDrawOp::CircleFill {
                cx: 4.0,
                cy: h * 0.5,
                r: 3.25,
                color: pal.waiting_dot,
            });
            x = 14.0;
            pal.text_secondary
        }
        _ => pal.text_dim,
    };

    let (disp, adv, _) =
        truncate_tail_line(frame, FontKind::Ui, FAUX_NONE, font_size, text, (col_w - x).max(60.0));
    entry.text_runs.push(ConvTextRun {
        x,
        baseline: (h + m.ascent - m.descent) * 0.5,
        font: FontKind::Ui,
        faux: FAUX_NONE,
        size: font_size,
        color,
        hover_rect: None,
        hover_color: None,
        text: disp.as_str().into(),
        char_start: 0,
        advances: adv.into_boxed_slice(),
        clip: None,
        strikethrough: false,
        strike_color: pal.text_dim,
    });
    entry.char_count = disp.chars().count();
    entry.plain_text = disp;
    entry.height = h;
}

// ============================================================================
// Text Measurement, CJK-Aware Wrapping, Truncation, & Vector Icons
// ============================================================================

struct WrappedLine {
    text: String,
    advances: Vec<f32>,
    width: f32,
}

fn measure_char_advances(
    frame: &mut Frame<'_>,
    font: FontKind,
    faux: Faux,
    size: f32,
    text: &str,
) -> Vec<f32> {
    if text.is_empty() {
        return Vec::new();
    }
    let chars: Vec<char> = text.chars().collect();
    frame.advances_faux(font, faux, size, &chars)
}

/// Word/grapheme wrapper that respects explicit newlines, breaks Latin words at
/// spaces, and wraps CJK characters cleanly at any boundary.
fn wrap_text(
    frame: &mut Frame<'_>,
    font: FontKind,
    faux: Faux,
    size: f32,
    text: &str,
    max_width: f32,
) -> Vec<WrappedLine> {
    let mut lines = Vec::new();
    let max_w = max_width.max(40.0);

    for raw_line in text.split('\n') {
        let clean = raw_line.strip_suffix('\r').unwrap_or(raw_line);
        if clean.is_empty() {
            lines.push(WrappedLine {
                text: String::new(),
                advances: Vec::new(),
                width: 0.0,
            });
            continue;
        }
        let chars: Vec<char> = clean.chars().collect();
        let advs = measure_char_advances(frame, font, faux, size, clean);
        debug_assert_eq!(chars.len(), advs.len());

        let mut start = 0usize;
        while start < chars.len() {
            let mut w = 0.0f32;
            let mut end = start;
            let mut last_break: Option<usize> = None;

            while end < chars.len() {
                let cw = advs[end];
                if end > start && w + cw > max_w {
                    break;
                }
                w += cw;
                let ch = chars[end];
                if ch.is_whitespace() || is_cjk(ch) || ch == '/' || ch == '-' {
                    last_break = Some(end + 1);
                }
                end += 1;
            }

            if end < chars.len()
                && let Some(brk) = last_break
                && brk > start
            {
                end = brk;
            }
            if end == start {
                end = (start + 1).min(chars.len());
            }

            let line_str: String = chars[start..end].iter().collect();
            let line_advs = advs[start..end].to_vec();
            let line_w: f32 = line_advs.iter().sum();
            lines.push(WrappedLine {
                text: line_str,
                advances: line_advs,
                width: line_w,
            });
            start = end;
        }
    }

    lines
}

fn truncate_tail_line(
    frame: &mut Frame<'_>,
    font: FontKind,
    faux: Faux,
    size: f32,
    text: &str,
    max_width: f32,
) -> (String, Vec<f32>, f32) {
    let single = text.replace('\n', " ");
    let advs = measure_char_advances(frame, font, faux, size, &single);
    let total_w: f32 = advs.iter().sum();
    if total_w <= max_width {
        return (single, advs, total_w);
    }
    let ell = "\u{2026}";
    let ell_w = frame.measure_faux(font, faux, size, ell);
    let budget = (max_width - ell_w).max(0.0);
    let mut acc = 0.0f32;
    let mut kept = String::new();
    let mut kept_advs = Vec::new();
    for (ch, &a) in single.chars().zip(advs.iter()) {
        if acc + a > budget {
            break;
        }
        kept.push(ch);
        kept_advs.push(a);
        acc += a;
    }
    kept.push('\u{2026}');
    kept_advs.push(ell_w);
    (kept, kept_advs, acc + ell_w)
}

fn truncate_middle_line(
    frame: &mut Frame<'_>,
    font: FontKind,
    faux: Faux,
    size: f32,
    text: &str,
    max_width: f32,
) -> (String, Vec<f32>, f32) {
    let single = text.replace('\n', " ");
    let advs = measure_char_advances(frame, font, faux, size, &single);
    let total_w: f32 = advs.iter().sum();
    if total_w <= max_width {
        return (single, advs, total_w);
    }
    let chars: Vec<char> = single.chars().collect();
    let ell = "\u{2026}";
    let ell_w = frame.measure_faux(font, faux, size, ell);
    let budget = (max_width - ell_w).max(0.0);
    let half = budget * 0.5;

    let mut left_n = 0usize;
    let mut lw = 0.0f32;
    while left_n < chars.len() && lw + advs[left_n] <= half {
        lw += advs[left_n];
        left_n += 1;
    }
    let mut right_start = chars.len();
    let mut rw = 0.0f32;
    while right_start > left_n && rw + advs[right_start - 1] <= (budget - lw) {
        right_start -= 1;
        rw += advs[right_start];
    }

    let mut out = String::new();
    let mut out_adv = Vec::new();
    for i in 0..left_n {
        out.push(chars[i]);
        out_adv.push(advs[i]);
    }
    out.push('\u{2026}');
    out_adv.push(ell_w);
    for i in right_start..chars.len() {
        out.push(chars[i]);
        out_adv.push(advs[i]);
    }
    (out, out_adv, lw + ell_w + rw)
}

fn truncate_head_line(
    frame: &mut Frame<'_>,
    font: FontKind,
    faux: Faux,
    size: f32,
    text: &str,
    max_width: f32,
) -> (String, Vec<f32>, f32) {
    let single = text.replace('\n', " ");
    let advs = measure_char_advances(frame, font, faux, size, &single);
    let total_w: f32 = advs.iter().sum();
    if total_w <= max_width {
        return (single, advs, total_w);
    }
    let chars: Vec<char> = single.chars().collect();
    let ell = "\u{2026}";
    let ell_w = frame.measure_faux(font, faux, size, ell);
    let budget = (max_width - ell_w).max(0.0);

    let mut start = chars.len();
    let mut rw = 0.0f32;
    while start > 0 && rw + advs[start - 1] <= budget {
        start -= 1;
        rw += advs[start];
    }
    let mut out = String::from("\u{2026}");
    let mut out_adv = vec![ell_w];
    for i in start..chars.len() {
        out.push(chars[i]);
        out_adv.push(advs[i]);
    }
    (out, out_adv, ell_w + rw)
}

fn hit_advances(doc_x: f32, start_x: f32, advances: &[f32]) -> (usize, f32) {
    let rel_x = doc_x - start_x;
    let mut col = 0usize;
    let mut acc = 0.0f32;
    if rel_x > 0.0 {
        for (ci, &adv) in advances.iter().enumerate() {
            if rel_x < acc + adv * 0.5 {
                col = ci;
                break;
            }
            acc += adv;
            col = ci + 1;
        }
    }
    let total_w: f32 = advances.iter().sum();
    let clamped_x = start_x + rel_x.clamp(0.0, total_w);
    (col, (doc_x - clamped_x).abs())
}

fn word_range_in_str(text: &str, char_pos: usize) -> (usize, usize) {
    let chars: Vec<char> = text.chars().collect();
    if chars.is_empty() {
        return (0, 0);
    }
    let idx = char_pos.min(chars.len().saturating_sub(1));
    let ch = chars[idx];
    if is_cjk(ch) {
        // Select contiguous CJK run up to punctuation/space
        let mut s = idx;
        let mut e = idx + 1;
        while s > 0 && is_cjk(chars[s - 1]) {
            s -= 1;
        }
        while e < chars.len() && is_cjk(chars[e]) {
            e += 1;
        }
        return (s, e);
    }
    let is_word = |c: char| (c.is_alphanumeric() && !is_cjk(c)) || c == '_';
    if !is_word(ch) {
        return (idx, idx + 1);
    }
    let mut s = idx;
    let mut e = idx + 1;
    while s > 0 && is_word(chars[s - 1]) {
        s -= 1;
    }
    while e < chars.len() && is_word(chars[e]) {
        e += 1;
    }
    (s, e)
}

fn is_cjk(c: char) -> bool {
    matches!(
        c as u32,
        0x3400..=0x4DBF
            | 0x4E00..=0x9FFF
            | 0xF900..=0xFAFF
            | 0x3040..=0x30FF
            | 0xAC00..=0xD7AF
    )
}

fn floor_char_boundary(s: &str, max_bytes: usize) -> usize {
    if max_bytes >= s.len() {
        return s.len();
    }
    let mut i = max_bytes;
    while i > 0 && !s.is_char_boundary(i) {
        i -= 1;
    }
    i
}

fn rounded_outline_strokes(x: f32, y: f32, w: f32, h: f32, r: f32) -> [Stroke; 8] {
    let r = r.min(w * 0.5).min(h * 0.5).max(0.0);
    let right = x + w;
    let bottom = y + h;
    [
        Stroke::Line(x + r, y, right - r, y),
        Stroke::Arc(right - r, y + r, r, -PI * 0.5, 0.0),
        Stroke::Line(right, y + r, right, bottom - r),
        Stroke::Arc(right - r, bottom - r, r, 0.0, PI * 0.5),
        Stroke::Line(right - r, bottom, x + r, bottom),
        Stroke::Arc(x + r, bottom - r, r, PI * 0.5, PI),
        Stroke::Line(x, bottom - r, x, y + r),
        Stroke::Arc(x + r, y + r, r, PI, PI * 1.5),
    ]
}

fn folder_icon(cx: f32, cy: f32) -> Vec<Stroke> {
    vec![
        Stroke::Line(cx - 5.0, cy - 3.8, cx - 1.2, cy - 3.8),
        Stroke::Line(cx - 1.2, cy - 3.8, cx + 0.1, cy - 2.3),
        Stroke::Line(cx + 0.1, cy - 2.3, cx + 5.0, cy - 2.3),
        Stroke::Line(cx + 5.0, cy - 2.3, cx + 5.0, cy + 3.8),
        Stroke::Line(cx + 5.0, cy + 3.8, cx - 5.0, cy + 3.8),
        Stroke::Line(cx - 5.0, cy + 3.8, cx - 5.0, cy - 3.8),
    ]
}

fn chevron_icon(cx: f32, cy: f32, expanded: bool, size: f32) -> Vec<Stroke> {
    if expanded {
        vec![
            Stroke::Line(cx - size, cy - size * 0.45, cx, cy + size * 0.55),
            Stroke::Line(cx, cy + size * 0.55, cx + size, cy - size * 0.45),
        ]
    } else {
        vec![
            Stroke::Line(cx - size * 0.45, cy - size, cx + size * 0.55, cy),
            Stroke::Line(cx + size * 0.55, cy, cx - size * 0.45, cy + size),
        ]
    }
}

fn tool_category_icon(category: u8, cx: f32, cy: f32) -> Vec<Stroke> {
    match category {
        // 0 = command (`>_`)
        0 => vec![
            Stroke::Line(cx - 4.0, cy - 3.0, cx - 1.0, cy),
            Stroke::Line(cx - 1.0, cy, cx - 4.0, cy + 3.0),
            Stroke::Line(cx + 0.5, cy + 3.0, cx + 4.5, cy + 3.0),
        ],
        // 1 = read (document)
        1 => vec![
            Stroke::Line(cx - 3.5, cy - 4.5, cx + 1.5, cy - 4.5),
            Stroke::Line(cx + 1.5, cy - 4.5, cx + 3.5, cy - 2.5),
            Stroke::Line(cx + 3.5, cy - 2.5, cx + 3.5, cy + 4.5),
            Stroke::Line(cx + 3.5, cy + 4.5, cx - 3.5, cy + 4.5),
            Stroke::Line(cx - 3.5, cy + 4.5, cx - 3.5, cy - 4.5),
            Stroke::Line(cx - 1.5, cy, cx + 1.5, cy),
            Stroke::Line(cx - 1.5, cy + 2.2, cx + 1.5, cy + 2.2),
        ],
        // 2 = search (magnifying glass)
        2 => vec![
            Stroke::Circle(cx - 1.0, cy - 1.0, 3.3),
            Stroke::Line(cx + 1.5, cy + 1.5, cx + 4.2, cy + 4.2),
        ],
        // 3 = edit (pencil)
        3 => vec![
            Stroke::Line(cx - 3.8, cy + 3.8, cx + 3.2, cy - 3.2),
            Stroke::Line(cx + 1.4, cy - 4.0, cx + 4.0, cy - 1.4),
            Stroke::Line(cx - 3.8, cy + 3.8, cx - 1.4, cy + 3.6),
        ],
        // 5 = thinking (thought bubble / sparkle)
        5 => vec![
            Stroke::Line(cx, cy - 4.5, cx + 1.4, cy - 1.4),
            Stroke::Line(cx + 1.4, cy - 1.4, cx + 4.5, cy),
            Stroke::Line(cx + 4.5, cy, cx + 1.4, cy + 1.4),
            Stroke::Line(cx + 1.4, cy + 1.4, cx, cy + 4.5),
            Stroke::Line(cx, cy + 4.5, cx - 1.4, cy + 1.4),
            Stroke::Line(cx - 1.4, cy + 1.4, cx - 4.5, cy),
            Stroke::Line(cx - 4.5, cy, cx - 1.4, cy - 1.4),
            Stroke::Line(cx - 1.4, cy - 1.4, cx, cy - 4.5),
        ],
        // 4 = other (wrench / diamond)
        _ => vec![
            Stroke::Circle(cx, cy, 3.2),
            Stroke::Line(cx - 4.5, cy, cx - 3.2, cy),
            Stroke::Line(cx + 3.2, cy, cx + 4.5, cy),
            Stroke::Line(cx, cy - 4.5, cx, cy - 3.2),
            Stroke::Line(cx, cy + 3.2, cx, cy + 4.5),
        ],
    }
}

fn copy_icon(x: f32, y: f32) -> Vec<Stroke> {
    vec![
        Stroke::Line(x + 2.5, y, x + 9.0, y),
        Stroke::Line(x + 9.0, y, x + 9.0, y + 7.5),
        Stroke::Line(x, y + 2.5, x + 6.5, y + 2.5),
        Stroke::Line(x + 6.5, y + 2.5, x + 6.5, y + 10.0),
        Stroke::Line(x + 6.5, y + 10.0, x, y + 10.0),
        Stroke::Line(x, y + 10.0, x, y + 2.5),
    ]
}

fn checkmark_icon(x: f32, y: f32, size: f32) -> Vec<Stroke> {
    vec![
        Stroke::Line(x, y + size * 0.55, x + size * 0.36, y + size * 0.88),
        Stroke::Line(x + size * 0.36, y + size * 0.88, x + size, y + size * 0.15),
    ]
}

fn bolt_icon(x: f32, y: f32) -> Vec<Stroke> {
    vec![
        Stroke::Line(x + 4.8, y + 0.5, x + 1.0, y + 5.2),
        Stroke::Line(x + 1.0, y + 5.2, x + 4.4, y + 5.2),
        Stroke::Line(x + 4.4, y + 5.2, x + 2.8, y + 9.5),
        Stroke::Line(x + 2.8, y + 9.5, x + 6.8, y + 4.6),
        Stroke::Line(x + 6.8, y + 4.6, x + 3.6, y + 4.6),
        Stroke::Line(x + 3.6, y + 4.6, x + 4.8, y + 0.5),
    ]
}

fn checklist_icon(cx: f32, cy: f32) -> Vec<Stroke> {
    vec![
        Stroke::Line(cx - 4.6, cy - 3.2, cx - 3.2, cy - 2.0),
        Stroke::Line(cx - 3.2, cy - 2.0, cx - 1.6, cy - 3.8),
        Stroke::Line(cx - 0.2, cy - 2.8, cx + 4.6, cy - 2.8),
        Stroke::Line(cx - 4.6, cy + 0.2, cx - 3.2, cy + 1.4),
        Stroke::Line(cx - 3.2, cy + 1.4, cx - 1.6, cy - 0.4),
        Stroke::Line(cx - 0.2, cy + 0.5, cx + 4.6, cy + 0.5),
        Stroke::Line(cx - 0.2, cy + 3.6, cx + 4.6, cy + 3.6),
        Stroke::Circle(cx - 3.2, cy + 3.6, 0.9),
    ]
}

fn alert_mark_icon(cx: f32, cy: f32) -> Vec<Stroke> {
    vec![
        Stroke::Line(cx, cy - 2.6, cx, cy + 0.5),
        Stroke::Line(cx, cy + 2.1, cx, cy + 2.5),
    ]
}

fn external_square_icon(x: f32, y: f32) -> Vec<Stroke> {
    vec![
        Stroke::Line(x, y + 2.0, x, y + 9.0),
        Stroke::Line(x, y + 9.0, x + 7.5, y + 9.0),
        Stroke::Line(x + 7.5, y + 9.0, x + 7.5, y + 5.5),
        Stroke::Line(x, y + 2.0, x + 3.5, y + 2.0),
        Stroke::Line(x + 4.0, y + 5.0, x + 9.0, y),
        Stroke::Line(x + 5.5, y, x + 9.0, y),
        Stroke::Line(x + 9.0, y, x + 9.0, y + 3.5),
    ]
}

fn arrow_up_right_icon(x: f32, y: f32) -> Vec<Stroke> {
    vec![
        Stroke::Line(x, y + 6.5, x + 6.5, y),
        Stroke::Line(x + 2.0, y, x + 6.5, y),
        Stroke::Line(x + 6.5, y, x + 6.5, y + 4.5),
    ]
}

/// Closed rounded square with an interior up-right arrow (matches SF Symbol `arrow.up.right.square`).
fn arrow_up_right_square_icon(x: f32, y: f32, size: f32) -> Vec<Stroke> {
    let mut strokes = Vec::with_capacity(11);
    strokes.extend_from_slice(&rounded_outline_strokes(x, y, size, size, 2.2));
    let pad = size * 0.30;
    let x0 = x + pad;
    let y0 = y + pad;
    let x1 = x + size - pad;
    let y1 = y + size - pad;
    let head = (x1 - x0) * 0.72;
    strokes.push(Stroke::Line(x0, y1, x1, y0));
    strokes.push(Stroke::Line(x1 - head, y0, x1, y0));
    strokes.push(Stroke::Line(x1, y0, x1, y0 + head));
    strokes
}

/// Vector glyphs matching the SF Symbol branch of `WincFileTypeIcon`.
fn file_type_symbol_icon(sym: &str, cx: f32, cy: f32) -> Vec<Stroke> {
    match sym {
        "terminal" => tool_category_icon(0, cx, cy),
        "code" => vec![
            Stroke::Line(cx - 2.6, cy - 2.8, cx - 5.2, cy),
            Stroke::Line(cx - 5.2, cy, cx - 2.6, cy + 2.8),
            Stroke::Line(cx - 0.8, cy + 3.4, cx + 0.8, cy - 3.4),
            Stroke::Line(cx + 2.6, cy - 2.8, cx + 5.2, cy),
            Stroke::Line(cx + 5.2, cy, cx + 2.6, cy + 2.8),
        ],
        "braces" => vec![
            Stroke::Line(cx - 1.5, cy - 4.0, cx - 3.2, cy - 4.0),
            Stroke::Line(cx - 3.2, cy - 4.0, cx - 3.2, cy - 1.0),
            Stroke::Line(cx - 3.2, cy - 1.0, cx - 4.4, cy),
            Stroke::Line(cx - 4.4, cy, cx - 3.2, cy + 1.0),
            Stroke::Line(cx - 3.2, cy + 1.0, cx - 3.2, cy + 4.0),
            Stroke::Line(cx - 3.2, cy + 4.0, cx - 1.5, cy + 4.0),
            Stroke::Line(cx + 1.5, cy - 4.0, cx + 3.2, cy - 4.0),
            Stroke::Line(cx + 3.2, cy - 4.0, cx + 3.2, cy - 1.0),
            Stroke::Line(cx + 3.2, cy - 1.0, cx + 4.4, cy),
            Stroke::Line(cx + 4.4, cy, cx + 3.2, cy + 1.0),
            Stroke::Line(cx + 3.2, cy + 1.0, cx + 3.2, cy + 4.0),
            Stroke::Line(cx + 3.2, cy + 4.0, cx + 1.5, cy + 4.0),
        ],
        "sliders" => vec![
            Stroke::Line(cx - 4.5, cy - 3.0, cx + 4.5, cy - 3.0),
            Stroke::Circle(cx - 1.5, cy - 3.0, 1.1),
            Stroke::Line(cx - 4.5, cy, cx + 4.5, cy),
            Stroke::Circle(cx + 1.8, cy, 1.1),
            Stroke::Line(cx - 4.5, cy + 3.0, cx + 4.5, cy + 3.0),
            Stroke::Circle(cx - 0.5, cy + 3.0, 1.1),
        ],
        "lock" => {
            let mut s = Vec::with_capacity(9);
            s.extend_from_slice(&rounded_outline_strokes(cx - 3.8, cy - 0.8, 7.6, 5.4, 1.2));
            s.push(Stroke::Arc(cx, cy - 1.2, 2.3, PI, 2.0 * PI));
            s
        }
        "box" => vec![
            Stroke::Line(cx, cy - 4.5, cx + 4.2, cy - 2.2),
            Stroke::Line(cx + 4.2, cy - 2.2, cx + 4.2, cy + 2.2),
            Stroke::Line(cx + 4.2, cy + 2.2, cx, cy + 4.5),
            Stroke::Line(cx, cy + 4.5, cx - 4.2, cy + 2.2),
            Stroke::Line(cx - 4.2, cy + 2.2, cx - 4.2, cy - 2.2),
            Stroke::Line(cx - 4.2, cy - 2.2, cx, cy - 4.5),
            Stroke::Line(cx - 4.2, cy - 2.2, cx, cy),
            Stroke::Line(cx + 4.2, cy - 2.2, cx, cy),
            Stroke::Line(cx, cy, cx, cy + 4.5),
        ],
        "git" => vec![
            Stroke::Circle(cx - 2.5, cy - 3.2, 1.3),
            Stroke::Circle(cx - 2.5, cy + 3.2, 1.3),
            Stroke::Circle(cx + 2.5, cy - 1.2, 1.3),
            Stroke::Line(cx - 2.5, cy - 1.9, cx - 2.5, cy + 1.9),
            Stroke::Line(cx - 2.5, cy + 1.8, cx + 2.5, cy + 0.1),
        ],
        "photo" => {
            let mut s = Vec::with_capacity(11);
            s.extend_from_slice(&rounded_outline_strokes(cx - 4.5, cy - 3.6, 9.0, 7.2, 1.3));
            s.push(Stroke::Line(cx - 3.6, cy + 2.4, cx - 1.0, cy - 0.4));
            s.push(Stroke::Line(cx - 1.0, cy - 0.4, cx + 1.2, cy + 1.6));
            s.push(Stroke::Line(cx + 1.2, cy + 1.6, cx + 3.5, cy - 0.6));
            s
        }
        "table" => {
            let mut s = Vec::with_capacity(10);
            s.extend_from_slice(&rounded_outline_strokes(cx - 4.5, cy - 3.6, 9.0, 7.2, 1.2));
            s.push(Stroke::Line(cx - 4.5, cy - 0.8, cx + 4.5, cy - 0.8));
            s.push(Stroke::Line(cx - 0.6, cy - 3.6, cx - 0.6, cy + 3.6));
            s
        }
        "db" => vec![
            Stroke::Line(cx - 3.8, cy - 2.6, cx + 3.8, cy - 2.6),
            Stroke::Line(cx - 3.8, cy - 2.6, cx - 3.8, cy + 2.8),
            Stroke::Line(cx + 3.8, cy - 2.6, cx + 3.8, cy + 2.8),
            Stroke::Line(cx - 3.8, cy + 2.8, cx + 3.8, cy + 2.8),
            Stroke::Line(cx - 3.8, cy + 0.1, cx + 3.8, cy + 0.1),
        ],
        "doc_text" => tool_category_icon(1, cx, cy),
        _ => vec![
            Stroke::Line(cx - 3.5, cy - 4.5, cx + 1.5, cy - 4.5),
            Stroke::Line(cx + 1.5, cy - 4.5, cx + 3.5, cy - 2.5),
            Stroke::Line(cx + 3.5, cy - 2.5, cx + 3.5, cy + 4.5),
            Stroke::Line(cx + 3.5, cy + 4.5, cx - 3.5, cy + 4.5),
            Stroke::Line(cx - 3.5, cy + 4.5, cx - 3.5, cy - 4.5),
        ],
    }
}

// ============================================================================
// Unit Tests
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;
    use crate::WincEmbed;

    struct WireBuilder {
        buf: Vec<u8>,
    }

    impl WireBuilder {
        fn new(base_dir: &str, item_count: u32) -> Self {
            let mut b = Self { buf: Vec::new() };
            b.buf.extend_from_slice(WIRE_MAGIC);
            b.str(base_dir);
            b.f32(820.0);
            b.f32(28.0);
            b.f32(22.0);
            b.f32(36.0);
            b.u8(1);
            b.u32(0x171717);
            b.u32(item_count);
            b
        }
        fn u8(&mut self, v: u8) {
            self.buf.push(v);
        }
        fn u32(&mut self, v: u32) {
            self.buf.extend_from_slice(&v.to_le_bytes());
        }
        fn f32(&mut self, v: f32) {
            self.u32(v.to_bits());
        }
        fn str(&mut self, s: &str) {
            self.u32(s.len() as u32);
            self.buf.extend_from_slice(s.as_bytes());
        }
        fn add_user_bubble(&mut self, id: &str, turn_id: &str, spacing: f32, text: &str) {
            self.add_user_bubble_with_files(id, turn_id, spacing, text, &[]);
        }
        fn add_user_bubble_with_files(
            &mut self,
            id: &str,
            turn_id: &str,
            spacing: f32,
            text: &str,
            files: &[(&str, &str, &str, &str, bool)],
        ) {
            self.add_user_bubble_full(id, turn_id, spacing, text, files, "");
        }
        fn add_user_bubble_full(
            &mut self,
            id: &str,
            turn_id: &str,
            spacing: f32,
            text: &str,
            files: &[(&str, &str, &str, &str, bool)],
            steer_label: &str,
        ) {
            self.u8(2);
            self.str(id);
            self.str(turn_id);
            self.f32(spacing);
            self.str(text);
            self.str(text);
            self.str("just now");
            self.str("");
            self.u8(0);
            self.u32(0);
            self.u32(files.len() as u32);
            for &(fid, path, name, subtitle, is_dir) in files {
                self.str(fid);
                self.str(path);
                self.str(name);
                self.str(subtitle);
                self.u8(u8::from(is_dir));
            }
            self.str(steer_label);
        }
        #[allow(clippy::too_many_arguments)]
        fn add_checklist_card(
            &mut self,
            id: &str,
            turn_id: &str,
            spacing: f32,
            count_label: &str,
            summary: &str,
            explanation: &str,
            progress: f32,
            tone: u8,
            is_running: bool,
            is_expanded: bool,
            steps: &[(&str, u8)],
        ) {
            self.u8(8);
            self.str(id);
            self.str(turn_id);
            self.f32(spacing);
            self.str(count_label);
            self.str(summary);
            self.str(explanation);
            self.f32(progress);
            self.u8(tone);
            self.u8(u8::from(is_running));
            self.u8(u8::from(is_expanded));
            self.u32(steps.len() as u32);
            for &(title, status) in steps {
                self.str(title);
                self.u8(status);
            }
        }
        fn add_tool_group(
            &mut self,
            id: &str,
            turn_id: &str,
            spacing: f32,
            summary: &str,
            expanded: bool,
        ) {
            self.u8(4);
            self.str(id);
            self.str(turn_id);
            self.f32(spacing);
            self.str(summary);
            self.u8(0);
            self.u8(u8::from(expanded));
            self.u32(0);
        }
        fn add_assistant_md(&mut self, id: &str, turn_id: &str, spacing: f32, md: &str) {
            self.u8(3);
            self.str(id);
            self.str(turn_id);
            self.f32(spacing);
            self.str(md);
            self.str(md);
            self.f32(1.0);
            self.str("");
            self.str("");
        }
        fn add_changed_files_card(
            &mut self,
            id: &str,
            turn_id: &str,
            spacing: f32,
            title: &str,
            additions: u32,
            deletions: u32,
            view_diff_label: &str,
            footer_toggle_label: &str,
            files: &[(&str, &str, &str, &str, &str, u32, u32, u32)],
        ) {
            self.u8(5);
            self.str(id);
            self.str(turn_id);
            self.f32(spacing);
            self.str(title);
            self.u32(additions);
            self.u32(deletions);
            self.str(view_diff_label);
            self.str(footer_toggle_label);
            self.u32(files.len() as u32);
            for &(diff_id, file_name, parent_dir, preview_path, badge, rgb, add, del) in files {
                self.str(diff_id);
                self.str(file_name);
                self.str(parent_dir);
                self.str(file_name);
                self.str(preview_path);
                self.str(badge);
                self.u32(rgb);
                self.u8(0);
                self.str("Deleted");
                self.u32(add);
                self.u32(del);
            }
        }
        fn add_subagents_card(
            &mut self,
            id: &str,
            turn_id: &str,
            spacing: f32,
            title: &str,
            running_label: &str,
            files_summary: &str,
            additions: u32,
            deletions: u32,
            has_diff_stats: bool,
            view_diff_label: &str,
            footer_toggle_label: &str,
            runs: &[(&str, u8, &str, &str, &str, u32, &str, u32, u32, bool)],
        ) {
            self.u8(7);
            self.str(id);
            self.str(turn_id);
            self.f32(spacing);
            self.str(title);
            self.str(running_label);
            self.str(files_summary);
            self.u32(additions);
            self.u32(deletions);
            self.u8(u8::from(has_diff_stats));
            self.str(view_diff_label);
            self.str(footer_toggle_label);
            self.u32(runs.len() as u32);
            for &(sub_id, status, name, desc, dur, fc, flabel, add, del, can_open) in runs {
                self.str(sub_id);
                self.u8(status);
                self.str(name);
                self.str(desc);
                self.str(dur);
                self.u32(fc);
                self.str(flabel);
                self.u32(add);
                self.u32(del);
                self.u8(u8::from(can_open));
            }
        }
        fn finish(self) -> Vec<u8> {
            self.buf
        }
    }

    #[test]
    fn subagents_card_renders_stats_quick_jump_and_diff_hit_boxes() {
        let mut wb = WireBuilder::new("", 1);
        wb.add_subagents_card(
            "s1",
            "t18",
            0.0,
            "2 subagents",
            "",
            "6 files",
            245,
            18,
            true,
            "View diff",
            "Show 1 more subagents",
            &[
                (
                    "sub-android",
                    0,
                    "hfl-android-developer",
                    "Android edit_m3u8 insert clip",
                    "16m 43s",
                    3,
                    "3 files",
                    140,
                    10,
                    true,
                ),
                (
                    "sub-ios",
                    1,
                    "hfl-ios-developer",
                    "iOS edit_m3u8 insert clip",
                    "14m 23s",
                    3,
                    "3 files",
                    105,
                    8,
                    true,
                ),
            ],
        );
        let wire = wb.finish();

        let mut embed = WincEmbed::new(880.0, 640.0, 2.0, true, 13.5).expect("embed");
        assert!(embed.open_conversation(&wire));
        assert!(crate::render::render_embed(&mut embed));

        // 1. Clicking row 1 name jumps to subagent transcript
        let (col_x, row0_y, pill_cx, pill_cy, header_btn_cx, header_btn_cy, footer_cy) = {
            let conv = embed.active_conversation().expect("conv");
            let entry = conv.cache.get("s1").expect("cached subagents card");
            assert!(entry.has_spinner, "running subagent should activate spinner");
            let pill = entry
                .hits
                .iter()
                .find(|h| matches!(h.action, ConvHitAction::OpenSubagentDiff { ref subagent_id, .. } if subagent_id == "sub-android"))
                .expect("subagent diff pill hitbox");
            let header_btn = entry
                .hits
                .iter()
                .find(|h| matches!(h.action, ConvHitAction::OpenTurnSubagentsDiff { .. }))
                .expect("header view diff hitbox");
            let footer = entry
                .hits
                .iter()
                .find(|h| matches!(h.action, ConvHitAction::ToggleSubagentsCard { .. }))
                .expect("footer toggle hitbox");
            let top = conv.item_tops[0];
            (
                conv.last_col_x,
                top + 39.0 + 16.0,
                conv.last_col_x + pill.rect.x + pill.rect.w * 0.5,
                top + pill.rect.y + pill.rect.h * 0.5,
                conv.last_col_x + header_btn.rect.x + header_btn.rect.w * 0.5,
                top + header_btn.rect.y + header_btn.rect.h * 0.5,
                top + footer.rect.y + footer.rect.h * 0.5,
            )
        };

        embed.handle_mouse_down(col_x + 48.0, row0_y, 1, false);
        embed.handle_mouse_up();
        let act = embed.take_action().expect("row click action");
        assert_eq!(act.kind, WincActionKind::ConvAction);
        assert_eq!(act.payload, "open_subagent\tt18\tsub-android");

        // 2. Clicking diff pill inside row 1 opens that subagent's diff
        embed.handle_mouse_down(pill_cx, pill_cy, 1, false);
        embed.handle_mouse_up();
        let diff_act = embed.take_action().expect("diff pill click action");
        assert_eq!(diff_act.payload, "open_subagent_diff\tt18\tsub-android");

        // 3. Clicking header View diff opens combined turn subagents diff
        embed.handle_mouse_down(header_btn_cx, header_btn_cy, 1, false);
        embed.handle_mouse_up();
        let hdr_act = embed.take_action().expect("header view diff action");
        assert_eq!(hdr_act.payload, "open_turn_subagents_diff\tt18");

        // 4. Clicking footer toggles card expansion
        embed.handle_mouse_down(col_x + 40.0, footer_cy, 1, false);
        embed.handle_mouse_up();
        let footer_act = embed.take_action().expect("footer toggle action");
        assert_eq!(footer_act.payload, "toggle_subagents_card\tt18");

        // 5. Right-click context target reports subagent_run
        let ctx = embed.conversation_hit_context(col_x + 48.0, row0_y);
        assert_eq!(ctx.as_deref(), Some("subagent_run\tt18\tsub-android"));
    }

    #[test]
    fn changed_files_card_matches_legacy_dividers_badges_and_typography() {
        let mut wb = WireBuilder::new("", 1);
        wb.add_changed_files_card(
            "d1",
            "t1",
            0.0,
            "8 files changed",
            45,
            6,
            "View diff",
            "Show 2 more files",
            &[
                (
                    "f1",
                    "conversation.rs",
                    "/repo/App/winc-embed/src",
                    "/repo/App/winc-embed/src/conversation.rs",
                    "RS",
                    0xE79A6C,
                    3,
                    0,
                ),
                (
                    "f2",
                    "WincConversationModel.swift",
                    "/repo/App/macos/Sources/Features/WincEditor",
                    "/repo/App/macos/Sources/Features/WincEditor/WincConversationModel.swift",
                    "SW",
                    0xF0845E,
                    5,
                    4,
                ),
                (
                    "f3",
                    "Cargo.toml",
                    "/repo/App/winc-embed",
                    "/repo/App/winc-embed/Cargo.toml",
                    "sym:box",
                    0xE79A6C,
                    2,
                    1,
                ),
            ],
        );
        let wire = wb.finish();

        let mut embed = WincEmbed::new(880.0, 640.0, 2.0, true, 13.5).expect("embed");
        assert!(embed.open_conversation(&wire));
        assert!(crate::render::render_embed(&mut embed));

        let conv = embed.active_conversation().expect("conv");
        let entry = conv.cache.get("d1").expect("cached card entry");

        // All horizontal 1px dividers inside the card must have subtle alpha (<= 0.09),
        // never the broken 0.60 opaque white line.
        let mut divider_count = 0usize;
        for op in &entry.chrome {
            if let ConvDrawOp::Rect { rect, color } = op
                && (rect.h - 1.0).abs() < 0.01
            {
                divider_count += 1;
                assert!(
                    color.a <= 0.09,
                    "divider alpha should stay subtle (<= 0.09), got {}",
                    color.a
                );
            }
            // No rounded badge pill background rectangles (16x15) should exist.
            if let ConvDrawOp::Rounded { rect, .. } = op {
                assert!(
                    !(rect.w <= 20.0 && rect.h <= 20.0),
                    "file-type icon should not render a pill background box: {rect:?}"
                );
            }
        }
        // 1 header divider + 2 row dividers + 1 footer divider = 4
        assert_eq!(divider_count, 4);

        // File names are rendered with bold emphasis matching legacy SwiftUI `.medium`.
        let name_runs: Vec<&ConvTextRun> = entry
            .text_runs
            .iter()
            .filter(|r| r.text.contains(".rs") || r.text.contains(".swift"))
            .collect();
        assert_eq!(name_runs.len(), 2);
        for run in name_runs {
            assert_eq!(run.faux, FAUX_BOLD);
        }
    }

    #[test]
    fn continuous_selection_crosses_tool_group_between_assistant_blocks() {
        let mut wb = WireBuilder::new("", 4);
        wb.add_user_bubble("u1", "t1", 0.0, "把本地的 adeck-bridge 和 superagent 合并");
        wb.add_assistant_md("m1", "t1", 14.0, "第一段结论 Rust hook-bridge 单测通过。");
        wb.add_tool_group("g1", "t1", 14.0, "耗时 1m 14s · 3 条命令", false);
        wb.add_assistant_md(
            "m2",
            "t1",
            14.0,
            "本地 adeck-bridge 已正式合并进统一的 Rust 二进制。",
        );
        let wire = wb.finish();

        let mut embed = WincEmbed::new(880.0, 640.0, 2.0, true, 13.5).expect("embed");
        assert!(embed.open_conversation(&wire));
        assert!(crate::render::render_embed(&mut embed));

        // Select All spans user bubble + assistant block 1 + tool group + assistant block 2
        embed.handle_command(crate::WincCommand::SelectAll, false, false);
        let all = embed.copy_selection().expect("selection text");
        assert!(all.contains("adeck-bridge"));
        assert!(all.contains("第一段结论"));
        assert!(all.contains("耗时 1m 14s · 3 条命令"));
        assert!(all.contains("本地 adeck-bridge 已正式合并"));

        // Click without dragging on tool group toggles it (emits ConvAction)
        embed.clear_selection();
        let (gx, gy) = {
            let conv = embed.active_conversation().expect("conv");
            let top = conv.item_tops[2];
            (conv.last_col_x + 30.0, top + 10.0)
        };
        embed.handle_mouse_down(gx, gy, 1, false);
        embed.handle_mouse_up();
        let action = embed.take_action().expect("tool group click action");
        assert_eq!(action.kind, WincActionKind::ConvAction);
        assert_eq!(action.payload, "toggle_tool_group\tt1\tg1");

        // Dragging from block 2 upward across tool group into block 1 selects continuously!
        let (start_x, start_y, end_x, end_y) = {
            let conv = embed.active_conversation().expect("conv");
            (
                conv.last_col_x + 120.0,
                conv.item_tops[3] + 10.0,
                conv.last_col_x,
                conv.item_tops[1] + 10.0,
            )
        };
        embed.handle_mouse_down(start_x, start_y, 1, false);
        embed.handle_mouse_drag(end_x, end_y);
        embed.handle_mouse_up();
        assert!(embed.take_action().is_none());
        let dragged = embed.copy_selection().expect("dragged cross-block selection");
        assert!(dragged.contains("第一段结论"));
        assert!(dragged.contains("耗时 1m 14s · 3 条命令"));
        assert!(dragged.contains("本地"));
    }

    #[test]
    fn incremental_update_preserves_unchanged_item_cache_and_unified_search() {
        let mut wb1 = WireBuilder::new("", 2);
        wb1.add_user_bubble("u1", "t1", 0.0, "Hello Alpha");
        wb1.add_assistant_md("m1", "t1", 14.0, "Alpha response body");
        let wire1 = wb1.finish();

        let mut embed = WincEmbed::new(840.0, 600.0, 2.0, true, 13.5).expect("embed");
        assert!(embed.open_conversation(&wire1));
        assert!(crate::render::render_embed(&mut embed));

        embed.set_search("Alpha", false, false, false);
        assert_eq!(embed.conversation_search_match_count(), 2);
        let r0 = embed.conversation_search_match_rect(0).expect("r0");
        let r1 = embed.conversation_search_match_rect(1).expect("r1");
        assert!(r0.w > 0.0 && r1.w > 0.0);
        assert!(r1.y > r0.y);

        // Stream an update to `m1` only; `u1` keeps its exact cache entry.
        let mut wb2 = WireBuilder::new("", 2);
        wb2.add_user_bubble("u1", "t1", 0.0, "Hello Alpha");
        wb2.add_assistant_md("m1", "t1", 14.0, "Alpha response body with another Alpha");
        let wire2 = wb2.finish();
        assert!(embed.update_conversation(&wire2));
        assert!(crate::render::render_embed(&mut embed));
        assert_eq!(embed.conversation_search_match_count(), 3);
    }

    #[test]
    fn turn_anchor_lookup_and_binary_search_active_turn_index() {
        let mut wb = WireBuilder::new("", 4);
        wb.add_user_bubble("u1", "t1", 0.0, "First prompt");
        wb.add_assistant_md("m1", "t1", 14.0, "First response");
        wb.add_user_bubble("u2", "t2", 28.0, "Second prompt");
        wb.add_assistant_md("m2", "t2", 14.0, "Second response");
        let wire = wb.finish();

        let mut embed = WincEmbed::new(840.0, 600.0, 2.0, true, 13.5).expect("embed");
        assert!(embed.open_conversation(&wire));
        assert!(embed.conversation_measure_height(840.0) > 0.0);

        let y1 = embed.conversation_turn_top_y("t1");
        let y2 = embed.conversation_turn_top_y("t2");
        assert!(y1 >= 0.0);
        assert!(y2 > y1);
        assert!(embed.conversation_turn_top_y("missing") < 0.0);
        let r1 = embed.conversation_turn_prompt_rect("t1");
        let r2 = embed.conversation_turn_prompt_rect("t2");
        assert!(r1.is_some());
        assert!(r2.is_some());
        assert!(r1.unwrap().w > 40.0 && r1.unwrap().h >= 36.0);
        assert!(r2.unwrap().y > r1.unwrap().y);
        assert!(embed.conversation_turn_prompt_rect("missing").is_none());

        assert_eq!(embed.conversation_active_turn_index(0.0), 0);
        assert_eq!(embed.conversation_active_turn_index(y1 + 1.0), 0);
        assert_eq!(embed.conversation_active_turn_index(y2 - 1.0), 0);
        assert_eq!(embed.conversation_active_turn_index(y2 + 1.0), 1);
        assert_eq!(embed.conversation_active_turn_index(y2 + 5000.0), 1);
    }

    #[test]
    fn details_block_with_table_toggles_open_and_closed_independently_per_item() {
        let details_md = concat!(
            "你更偏好哪种明度层次：\n\n",
            "<details>\n",
            "<summary>两种同色相色阶对比（以默认主题 `#282C34` 为例）</summary>\n\n",
            "| 区域 | 现状（纯黑） | 方案 A：与终端完全同底 | 方案 B：同色相略深半阶 |\n",
            "| --- | --- | --- | --- |\n",
            "| 左右侧栏（参考） | `#29323B` / `#2A2F39` | `#29323B` / `#2A2F39` | `#29323B` / `#2A2F39` |\n",
            "| 中间画布 & 顶栏 | `#171717` | **`#282C34`** | **`#22262E`** |\n",
            "| 代码块底色 | `#1C1C1C` | `#21252C` | `#1C2027` |\n\n",
            "</details>"
        );
        let summary_link_md = concat!(
            "<details>\n",
            "<summary>See <a href=\"https://example.com/spec\">spec</a> for comparison</summary>\n\n",
            "HiddenSpecBody\n\n",
            "</details>"
        );

        let mut wb = WireBuilder::new("", 3);
        wb.add_assistant_md("m1", "t1", 0.0, details_md);
        wb.add_assistant_md("m2", "t2", 14.0, details_md);
        wb.add_assistant_md("m3", "t3", 14.0, summary_link_md);
        let wire = wb.finish();

        let mut embed = WincEmbed::new(880.0, 1200.0, 2.0, true, 13.5).expect("embed");
        assert!(embed.open_conversation(&wire));
        let initial_expanded_h = embed.conversation_measure_height(880.0);
        assert!(crate::render::render_embed(&mut embed));

        // Table-containing <details> blocks start expanded by default (both m1 and m2),
        // while non-table <details> (m3) stays collapsed until clicked.
        embed.set_search("左右侧栏", false, false, false);
        assert_eq!(embed.conversation_search_match_count(), 2);
        embed.handle_command(crate::WincCommand::SelectAll, false, false);
        let initial_selected = embed.copy_selection().expect("initial selected text");
        assert!(initial_selected.contains("左右侧栏（参考）"));
        assert!(initial_selected.contains("方案 A：与终端完全同底"));
        assert!(!initial_selected.contains("HiddenSpecBody"));
        embed.clear_selection();

        // Locate the first item's <details> disclosure link rect.
        let (dx, dy) = {
            let conv = embed.active_conversation().expect("conv");
            let (rect, _, _) = conv
                .frame_md_links
                .iter()
                .find(|(_, idx, url)| *idx == 0 && url.starts_with(DETAILS))
                .expect("m1 details disclosure link");
            (rect.x + rect.w * 0.5, rect.y + rect.h * 0.5)
        };

        // Hover shows pointing hand; right-click reports assistant block, never an internal details URL.
        embed.handle_mouse_move(dx, dy);
        assert_eq!(embed.status().cursor_kind, WincCursorKind::PointingHand);
        assert_eq!(
            embed.conversation_hit_context(dx, dy).as_deref(),
            Some("assistant\tt1\tm1")
        );

        // Click m1's <details> summary -> collapses ONLY m1 without emitting OpenFile.
        embed.handle_mouse_down(dx, dy, 1, false);
        embed.handle_mouse_up();
        assert!(
            embed.take_action().is_none(),
            "clicking <details> must toggle locally without emitting OpenFile"
        );
        let collapsed_one_h = embed.conversation_measure_height(880.0);
        assert!(
            initial_expanded_h > collapsed_one_h + 60.0,
            "collapsing <details> table should decrease total height ({initial_expanded_h} -> {collapsed_one_h})"
        );
        assert!(crate::render::render_embed(&mut embed));

        // Only m1 collapsed; m2's identical table <details> remains expanded (1 match, not 0).
        assert_eq!(embed.conversation_search_match_count(), 1);

        // Clicking m1's <details> summary again re-expands it cleanly back to initial height.
        embed.handle_mouse_down(dx, dy, 1, false);
        embed.handle_mouse_up();
        assert!(embed.take_action().is_none());
        let reexpanded_h = embed.conversation_measure_height(880.0);
        assert!(
            (reexpanded_h - initial_expanded_h).abs() < 1.0,
            "re-expanding <details> should restore height ({reexpanded_h} vs {initial_expanded_h})"
        );
        assert!(crate::render::render_embed(&mut embed));
        assert_eq!(embed.conversation_search_match_count(), 2);

        // Clicking an inline link inside <summary> opens the URL instead of toggling <details>.
        let (link_x, link_y, toggle_x, toggle_y) = {
            let conv = embed.active_conversation().expect("conv");
            let (link_r, _, _) = conv
                .frame_md_links
                .iter()
                .find(|(_, idx, url)| *idx == 2 && url.as_ref() == "https://example.com/spec")
                .expect("inline link inside summary");
            let (details_r, _, _) = conv
                .frame_md_links
                .iter()
                .find(|(_, idx, url)| *idx == 2 && url.starts_with(DETAILS))
                .expect("m3 details toggle");
            (
                link_r.x + link_r.w * 0.5,
                link_r.y + link_r.h * 0.5,
                (link_r.right() + 40.0).min(details_r.right() - 8.0),
                details_r.y + details_r.h * 0.5,
            )
        };
        embed.handle_mouse_down(link_x, link_y, 1, false);
        embed.handle_mouse_up();
        let act = embed.take_action().expect("inline summary link action");
        assert_eq!(act.kind, WincActionKind::OpenUrl);
        assert_eq!(act.payload, "https://example.com/spec");

        // Clicking elsewhere on m3's summary row expands m3.
        embed.handle_mouse_down(toggle_x, toggle_y, 1, false);
        embed.handle_mouse_up();
        assert!(embed.take_action().is_none());
        assert!(crate::render::render_embed(&mut embed));
        embed.handle_command(crate::WincCommand::SelectAll, false, false);
        let selected_m3 = embed.copy_selection().expect("selected text after m3 expand");
        assert!(selected_m3.contains("HiddenSpecBody"));
    }

    #[test]
    fn details_block_with_nested_or_streamed_table_expands_automatically() {
        let nested_md = concat!(
            "<details>\n",
            "<summary>Outer wrapper</summary>\n\n",
            "> <details>\n",
            "> <summary>Inner table</summary>\n>\n",
            "> | Col1 | Col2 |\n",
            "> | --- | --- |\n",
            "> | NestedCellA | NestedCellB |\n>\n",
            "> </details>\n\n",
            "</details>"
        );
        let partial_md = concat!(
            "<details>\n",
            "<summary>Streaming comparison</summary>\n\n",
            "Preparing comparison...\n\n",
            "</details>"
        );
        let completed_md = concat!(
            "<details>\n",
            "<summary>Streaming comparison</summary>\n\n",
            "| Item | Value |\n",
            "| --- | --- |\n",
            "| StreamedRow | ReadyValue |\n\n",
            "</details>"
        );

        let mut wb1 = WireBuilder::new("", 2);
        wb1.add_assistant_md("nested", "t1", 0.0, nested_md);
        wb1.add_assistant_md("stream", "t2", 14.0, partial_md);
        let wire1 = wb1.finish();

        let mut embed = WincEmbed::new(880.0, 900.0, 2.0, true, 13.5).expect("embed");
        assert!(embed.open_conversation(&wire1));
        assert!(crate::render::render_embed(&mut embed));

        embed.handle_command(crate::WincCommand::SelectAll, false, false);
        let initial = embed.copy_selection().expect("initial selection");
        assert!(initial.contains("NestedCellA"));
        assert!(!initial.contains("Preparing comparison..."));
        embed.clear_selection();

        // Once table rows stream in for the second item, its <details> auto-expands.
        let mut wb2 = WireBuilder::new("", 2);
        wb2.add_assistant_md("nested", "t1", 0.0, nested_md);
        wb2.add_assistant_md("stream", "t2", 14.0, completed_md);
        let wire2 = wb2.finish();
        assert!(embed.open_conversation(&wire2));
        assert!(crate::render::render_embed(&mut embed));

        embed.handle_command(crate::WincCommand::SelectAll, false, false);
        let after_stream = embed.copy_selection().expect("streamed selection");
        assert!(after_stream.contains("StreamedRow"));
        assert!(after_stream.contains("ReadyValue"));
    }

    #[test]
    fn conv_palette_derives_option_a_surfaces_from_terminal_theme_bg() {
        let default_dark = ConvPalette::for_theme(true, None);
        assert_eq!(default_dark.canvas_bg, Color::hex(0x282C34));
        assert_ne!(default_dark.card_bg, Color::hex(0x1F1F1F));
        assert_ne!(default_dark.user_bubble_bg, Color::hex(0x262626));
        assert_ne!(default_dark.code_bg, Color::hex(0x1C1C1C));
        assert_ne!(default_dark.card_bg, default_dark.canvas_bg);
        assert_ne!(default_dark.user_bubble_bg, default_dark.canvas_bg);
        assert_ne!(default_dark.code_bg, default_dark.canvas_bg);

        let tokyo = ConvPalette::for_theme(true, Some(0x1A1B26));
        assert_eq!(tokyo.canvas_bg, Color::hex(0x1A1B26));
        assert_ne!(tokyo.card_bg, default_dark.card_bg);

        let latte = ConvPalette::for_theme(false, Some(0xEFF1F5));
        assert_eq!(latte.canvas_bg, Color::hex(0xEFF1F5));
        assert_ne!(latte.user_bubble_bg, latte.canvas_bg);
        assert_eq!(default_dark.highlight_fg, Color::hex(0x7AE0F5));
        assert_eq!(latte.highlight_fg, Color::hex(0x1B7B9E));
    }

    #[test]
    fn user_bubble_renders_file_attachment_chips_with_open_and_context_hits() {
        let pdf_a = "/Users/dev/docs/a.pdf";
        let dir_b = "/Users/dev/docs/sub/";
        let mut wb = WireBuilder::new("/Users/dev", 1);
        wb.add_user_bubble_with_files(
            "t1:prompt",
            "t1",
            0.0,
            "帮我看看这两份文档，哪个更合适？",
            &[
                (pdf_a, pdf_a, "示例方案-年度计划A.pdf", "/Users/dev/docs", false),
                (dir_b, dir_b, "sub", "/Users/dev/docs", true),
            ],
        );
        let wire = wb.finish();

        let decoded = decode_document(&wire).expect("decode user bubble with file attachments");
        match &decoded.items[0].kind {
            ConvItemKind::UserBubble {
                file_attachments, ..
            } => {
                assert_eq!(file_attachments.len(), 2);
                assert_eq!(file_attachments[0].name, "示例方案-年度计划A.pdf");
                assert_eq!(file_attachments[0].subtitle, "/Users/dev/docs");
                assert!(!file_attachments[0].is_dir);
                assert!(file_attachments[1].is_dir);
            }
            _ => panic!("expected UserBubble"),
        }

        let mut embed = WincEmbed::new(820.0, 480.0, 2.0, true, 13.5).expect("embed");
        assert!(embed.open_conversation(&wire));
        assert!(crate::render::render_embed(&mut embed));

        // Verify the file chip hit box fires OpenFile with the full path and exposes its context menu target.
        let (chip_x, chip_y, ctx) = {
            let conv = embed.active_conversation().expect("conv view");
            let entry = conv.cache.get("t1:prompt").expect("prompt cache entry");
            let bubble = entry.prompt_bubble_rect.expect("bubble rect");
            let cx = conv.last_col_x + bubble.x + 24.0;
            let cy = conv.last_area.y + conv.item_tops[0] + 24.0;
            (cx, cy, conv.hit_context(cx, cy))
        };
        assert_eq!(
            ctx.as_deref(),
            Some(format!("file_attachment\tt1\t{pdf_a}").as_str())
        );

        embed.handle_mouse_down(chip_x, chip_y, 1, false);
        embed.handle_mouse_up();
        let action = embed.take_action().expect("open file action");
        assert_eq!(action.kind, WincActionKind::OpenFile);
        assert_eq!(action.payload, pdf_a);

        // Select All must copy only the visible prompt text, never raw @path tokens.
        embed.handle_command(crate::WincCommand::SelectAll, false, false);
        let selected = embed.copy_selection().expect("selected prompt text");
        assert_eq!(selected, "帮我看看这两份文档，哪个更合适？");
        assert!(!selected.contains("/Users/dev/docs/a.pdf"));
    }

    #[test]
    fn user_bubble_steer_pill_emits_steer_prompt_action() {
        let mut wb = WireBuilder::new("/Users/dev", 1);
        wb.add_user_bubble_full("t2:prompt", "t2", 0.0, "Queued prompt", &[], "Steer now");
        let wire = wb.finish();

        let mut embed = WincEmbed::new(820.0, 480.0, 2.0, true, 13.5).expect("embed");
        assert!(embed.open_conversation(&wire));
        assert!(crate::render::render_embed(&mut embed));

        let (click_x, click_y) = {
            let conv = embed.active_conversation().expect("conv view");
            let entry = conv.cache.get("t2:prompt").expect("prompt cache entry");
            let steer_hit = entry
                .hits
                .iter()
                .find(|h| matches!(h.action, ConvHitAction::SteerPrompt { .. }))
                .expect("steer hit box");
            (
                conv.last_col_x + steer_hit.rect.x + steer_hit.rect.w * 0.5,
                conv.last_area.y + conv.item_tops[0] + steer_hit.rect.y + steer_hit.rect.h * 0.5,
            )
        };

        embed.handle_mouse_down(click_x, click_y, 1, false);
        embed.handle_mouse_up();
        let action = embed.take_action().expect("steer action");
        assert_eq!(action.kind, WincActionKind::ConvAction);
        assert_eq!(action.payload, "steer_prompt\tt2");
    }

    #[test]
    fn checklist_card_renders_inline_and_toggles_per_turn() {
        let mut wb = WireBuilder::new("/Users/dev", 1);
        wb.add_checklist_card(
            "t1:checklist",
            "t1",
            12.0,
            "2/3 steps",
            "Build app",
            "",
            2.0 / 3.0,
            1,
            true,
            true,
            &[("Check git", 2), ("Build app", 1), ("Verify", 0)],
        );
        let wire = wb.finish();

        let decoded = decode_document(&wire).expect("decode checklist card");
        match &decoded.items[0].kind {
            ConvItemKind::ChecklistCard { steps, .. } => assert_eq!(steps.len(), 3),
            _ => panic!("expected ChecklistCard"),
        }

        let mut embed = WincEmbed::new(820.0, 480.0, 2.0, true, 13.5).expect("embed");
        assert!(embed.open_conversation(&wire));
        assert!(crate::render::render_embed(&mut embed));

        let (hx, hy, ctx, has_spinner) = {
            let conv = embed.active_conversation().expect("conv view");
            let entry = conv.cache.get("t1:checklist").expect("checklist cache entry");
            assert!(entry.height > 70.0);
            let hx = conv.last_col_x + 40.0;
            let hy = conv.last_area.y + conv.item_tops[0] + 16.0;
            (hx, hy, conv.hit_context(hx, hy), entry.has_spinner)
        };
        assert!(has_spinner);
        assert_eq!(ctx.as_deref(), Some("checklist\tt1"));

        embed.handle_mouse_down(hx, hy, 1, false);
        embed.handle_mouse_up();
        let action = embed.take_action().expect("toggle checklist action");
        assert_eq!(action.kind, WincActionKind::ConvAction);
        assert_eq!(action.payload, "toggle_checklist_card\tt1");
    }
}
