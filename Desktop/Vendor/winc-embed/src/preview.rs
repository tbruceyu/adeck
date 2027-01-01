//! Native Winc preview renderers for Markdown, DOCX/EPUB/LaTeX, SVG, Raster Images,
//! CSV/TSV/XLSX Tables, and PDF documents.

use std::collections::{HashMap, HashSet};
use std::hash::{Hash, Hasher};
use std::ops::{ControlFlow, Range};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use winc_preview::image::{Picture, Pixels};
use winc_preview::markdown::{Block, Markdown};
use winc_preview::pdf;
use winc_preview::table::{self, Table};
use winc_render::{Color, Faux, FontKind, Frame, Rect, Stroke};
use winc_search::{Matcher, Options as SearchOptions};
use winc_typeset::{
    Colors as TypesetColors, Cx, DETAILS, Env, ImageSlot, Item, LaidBlock, Memo, Out,
    SCROLL_BAR_ROOM, margins,
};

use crate::palette::Palette;

/// Maximum reading column width in logical pixels (matches upstream Winc).
const MAX_WIDTH: f32 = 760.0;
/// Wide-viewport horizontal padding in logical pixels.
const PAD_WIDE: f32 = 48.0;
/// Compact-viewport horizontal padding in logical pixels.
const PAD_NARROW: f32 = 24.0;
/// Top and bottom document padding in logical pixels.
const PAD_Y: f32 = 32.0;
/// Width of the right-edge overlay scrollbar track.
const SCROLLBAR_W: f32 = 8.0;
/// Minimum zoom factor for images and PDFs.
const MIN_ZOOM: f32 = 0.1;
/// Maximum zoom factor for images and PDFs.
const MAX_ZOOM: f32 = 16.0;

/// Built-in Winc preview kind for the currently opened file.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WincPreviewKind {
    None = 0,
    Markdown = 1,
    Svg = 2,
    Image = 3,
    Table = 4,
    Document = 5,
    Pdf = 6,
}

/// Active view mode for files that support preview rendering.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WincPreviewMode {
    Source = 0,
    Split = 1,
    Preview = 2,
}

/// Cursor shape requested by the view under the current pointer position.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WincCursorKind {
    Arrow = 0,
    IBeam = 1,
    PointingHand = 2,
    ResizeLeftRight = 3,
}

/// Host action emitted by user interaction inside a Winc preview (e.g. link click, copy).
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WincActionKind {
    None = 0,
    OpenUrl = 1,
    OpenFile = 2,
    CopiedText = 3,
    ConvAction = 4,
    BlameClick = 5,
}

/// Queued action for the macOS host to execute.
#[derive(Debug, Clone)]
pub struct PendingAction {
    pub kind: WincActionKind,
    pub payload: String,
}

/// Cached interactive hit targets collected during Markdown preview rendering.
#[derive(Debug, Clone)]
enum HitTarget {
    Link {
        rect: Rect,
        url: Arc<str>,
    },
    Check {
        rect: Rect,
        block_index: usize,
        source_offset: u32,
    },
    CodeCopy {
        rect: Rect,
        text: Arc<str>,
    },
    TocBar {
        rect: Rect,
        target_y: f32,
    },
}

/// Heading metadata used for the subtle left-margin Winc TOC bars.
#[derive(Debug, Clone)]
struct HeadingMark {
    level: u8,
    y: f32,
}

/// Active preview state attached to a `WincEmbed` file session.
pub enum PreviewState {
    Markdown(Box<MarkdownPreview>),
    Picture(Box<PicturePreview>),
    Table(Box<TablePreview>),
    Pdf(Box<PdfPreview>),
}

impl PreviewState {
    pub fn kind(&self) -> WincPreviewKind {
        match self {
            PreviewState::Markdown(md) => {
                if md.is_converted_document {
                    WincPreviewKind::Document
                } else {
                    WincPreviewKind::Markdown
                }
            }
            PreviewState::Picture(pic) => {
                if pic.is_svg {
                    WincPreviewKind::Svg
                } else {
                    WincPreviewKind::Image
                }
            }
            PreviewState::Table(_) => WincPreviewKind::Table,
            PreviewState::Pdf(_) => WincPreviewKind::Pdf,
        }
    }

    /// Whether the underlying file has editable source text (supports Source / Split modes).
    pub fn supports_source(&self) -> bool {
        match self {
            PreviewState::Markdown(md) => !md.read_only_converted,
            PreviewState::Picture(pic) => pic.is_svg,
            PreviewState::Table(tbl) => tbl.is_delimited,
            PreviewState::Pdf(_) => false,
        }
    }
}

/// Determines the Winc preview kind for a given file path.
pub fn detect_preview_kind(path: &Path) -> WincPreviewKind {
    if winc_preview::markdown::is_markdown(path) {
        return WincPreviewKind::Markdown;
    }
    if winc_preview::image::is_svg(path) {
        return WincPreviewKind::Svg;
    }
    if winc_preview::image::is_image(path) {
        return WincPreviewKind::Image;
    }
    if pdf::is_pdf(path) && pdf::supported() {
        return WincPreviewKind::Pdf;
    }
    if table::is_workbook(path) || table::is_delimited(path) {
        return WincPreviewKind::Table;
    }
    if winc_preview::docx::is_docx(path)
        || winc_preview::epub::is_epub(path)
        || is_latex(path)
    {
        return WincPreviewKind::Document;
    }
    WincPreviewKind::None
}

/// Returns true if `path` has a LaTeX extension (`.tex` / `.ltx`).
pub fn is_latex(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| e.eq_ignore_ascii_case("tex") || e.eq_ignore_ascii_case("ltx"))
}

// ============================================================================
// Markdown / DOCX / EPUB / LaTeX Preview (`winc-preview` + `winc-typeset`)
// ============================================================================

#[derive(Debug, Clone, PartialEq)]
struct LayoutKey {
    width_bits: u32,
    base_bits: u32,
    dark: bool,
    inline_mode: bool,
    custom_bg: Option<u32>,
    parse_rev: u64,
    toggle_hash: u64,
    images_rev: u64,
}

/// Search parameters applied to rendered Markdown preview blocks.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MarkdownSearchSpec {
    pub query: String,
    pub case_sensitive: bool,
    pub whole_word: bool,
    pub regex: bool,
    pub active_match: Option<usize>,
}

#[derive(Debug, Clone, PartialEq)]
struct MarkdownSearchCacheKey {
    layout_key: Option<LayoutKey>,
    query: String,
    case_sensitive: bool,
    whole_word: bool,
    regex: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct MarkdownSearchMatch {
    block_idx: usize,
    char_start: usize,
    char_end: usize,
}

/// Expands any `<details>` block containing a table (directly or nested) by default so
/// comparison tables in Agent/Bot conversation responses are immediately visible without
/// an extra click, while still allowing users to collapse and re-expand them via `<summary>`.
///
/// Returns `true` if `blocks` contains at least one `Block::Table` anywhere in its subtree.
pub(crate) fn expand_table_details(blocks: &mut [Block]) -> bool {
    let mut contains_table = false;
    for block in blocks {
        let block_has_table = match block {
            Block::Table(_, _, _) => true,
            Block::Details { open, blocks, .. } => {
                let inner_has_table = expand_table_details(blocks);
                if inner_has_table {
                    *open = true;
                }
                inner_has_table
            }
            Block::Quote(_, inner) | Block::Footnote(_, inner) => expand_table_details(inner),
            Block::List(_, items) => {
                let mut list_has_table = false;
                for item in items {
                    if expand_table_details(&mut item.blocks) {
                        list_has_table = true;
                    }
                }
                list_has_table
            }
            Block::Paragraph(_)
            | Block::Heading(_, _)
            | Block::Code { .. }
            | Block::Math(_, _)
            | Block::Rule(_) => false,
        };
        if block_has_table {
            contains_table = true;
        }
    }
    contains_table
}

/// Native Winc Markdown renderer state (also powers DOCX, EPUB, and LaTeX previews).
pub struct MarkdownPreview {
    pub base_dir: Option<PathBuf>,
    pub is_latex: bool,
    pub is_converted_document: bool,
    pub read_only_converted: bool,
    pub inline_mode: bool,
    pub custom_bg: Option<Color>,
    pub custom_bg_rgb: Option<u32>,
    parsed: Markdown,
    parsed_revision: u64,
    source_text: String,
    memo: Memo,
    blocks: Vec<LaidBlock>,
    tops: Vec<f32>,
    starts: Vec<usize>,
    total_chars: usize,
    total_height: f32,
    pub scroll_y: f32,
    hscroll: HashMap<(usize, usize), f32>,
    images: HashMap<PathBuf, ImageSlot>,
    embedded_media: HashMap<String, Arc<[u8]>>,
    images_rev: u64,
    toggled: HashSet<u64>,
    layout_key: Option<LayoutKey>,
    hits: Vec<HitTarget>,
    headings: Vec<HeadingMark>,
    selection: Option<(usize, usize)>,
    selecting: bool,
    last_cursor_source_line: Option<usize>,
    pub hovered_code_index: Option<usize>,
    last_area: Rect,
    last_column_x: f32,
    last_column_w: f32,
    search_cache_key: Option<MarkdownSearchCacheKey>,
    search_matches: Vec<MarkdownSearchMatch>,
    block_match_ranges: Vec<Range<usize>>,
    search_has_error: bool,
}

impl MarkdownPreview {
    pub fn new(
        text: &str,
        revision: u64,
        base_dir: Option<PathBuf>,
        is_latex: bool,
        is_converted_document: bool,
        read_only_converted: bool,
        media: Vec<(String, Arc<[u8]>)>,
    ) -> Self {
        let rendered_md = if is_latex {
            winc_preview::latex::to_markdown(text).markdown
        } else {
            text.to_owned()
        };
        let parsed = winc_preview::markdown::parse(&rendered_md);
        let embedded_media: HashMap<String, Arc<[u8]>> = media.into_iter().collect();

        Self {
            base_dir,
            is_latex,
            is_converted_document,
            read_only_converted,
            inline_mode: false,
            custom_bg: None,
            custom_bg_rgb: None,
            parsed,
            parsed_revision: revision,
            source_text: rendered_md,
            memo: Memo::default(),
            blocks: Vec::new(),
            tops: Vec::new(),
            starts: Vec::new(),
            total_chars: 0,
            total_height: 0.0,
            scroll_y: 0.0,
            hscroll: HashMap::new(),
            images: HashMap::new(),
            embedded_media,
            images_rev: 0,
            toggled: HashSet::new(),
            layout_key: None,
            hits: Vec::new(),
            headings: Vec::new(),
            selection: None,
            selecting: false,
            last_cursor_source_line: None,
            hovered_code_index: None,
            last_area: Rect::new(0.0, 0.0, 0.0, 0.0),
            last_column_x: 0.0,
            last_column_w: 0.0,
            search_cache_key: None,
            search_matches: Vec::new(),
            block_match_ranges: Vec::new(),
            search_has_error: false,
        }
    }

    /// Re-parses the Markdown if the underlying source `Document` revision changed.
    pub fn sync_source(&mut self, text: &str, revision: u64) {
        if self.read_only_converted || self.parsed_revision == revision {
            return;
        }
        let rendered_md = if self.is_latex {
            winc_preview::latex::to_markdown(text).markdown
        } else {
            text.to_owned()
        };
        let mut parsed = winc_preview::markdown::parse(&rendered_md);
        if self.inline_mode {
            expand_table_details(&mut parsed.blocks);
        }
        self.parsed = parsed;
        self.source_text = rendered_md;
        self.parsed_revision = revision;
        self.layout_key = None;
    }

    /// Syncs preview scroll offset roughly to the active source top line in Split mode.
    pub fn sync_scroll_to_source_line(&mut self, source_line: f64, total_source_lines: usize) {
        if self.parsed.blocks.is_empty() || self.tops.is_empty() {
            return;
        }
        // Map source line -> byte offset in `source_text` for accurate block sync.
        if !self.is_latex && !self.read_only_converted {
            let target_line = source_line.max(0.0).floor() as usize;
            let mut byte_off = 0usize;
            for (idx, line) in self.source_text.split_inclusive('\n').enumerate() {
                if idx >= target_line {
                    break;
                }
                byte_off += line.len();
            }
            if let Some(pos) = self
                .parsed
                .ranges
                .iter()
                .rposition(|span| span.start <= byte_off)
            {
                let y = self.tops.get(pos).copied().unwrap_or(0.0);
                let max_scroll = (self.total_height - self.last_area.h).max(0.0);
                self.scroll_y = (y - PAD_Y).clamp(0.0, max_scroll);
                return;
            }
        }
        if total_source_lines > 1 {
            let ratio = (source_line / (total_source_lines as f64)).clamp(0.0, 1.0) as f32;
            let max_scroll = (self.total_height - self.last_area.h).max(0.0);
            self.scroll_y = (ratio * max_scroll).clamp(0.0, max_scroll);
        }
    }

    fn toggle_hash(&self) -> u64 {
        let mut h = std::collections::hash_map::DefaultHasher::new();
        let mut ids: Vec<u64> = self.toggled.iter().copied().collect();
        ids.sort_unstable();
        ids.hash(&mut h);
        h.finish()
    }

    fn load_wanted_images(&mut self, wanted: Vec<(PathBuf, String)>) -> bool {
        let mut loaded_any = false;
        for (path, raw_url) in wanted {
            if self.images.contains_key(&path) {
                continue;
            }
            let result = if let Some(bytes) = self.embedded_media.get(raw_url.trim()) {
                winc_preview::image::load_bytes(bytes)
            } else if winc_preview::image::is_svg(&path) {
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

    pub fn set_inline_mode(&mut self, inline: bool, custom_bg_rgb: Option<u32>) {
        let next_bg = custom_bg_rgb.map(Color::hex);
        if self.inline_mode != inline || self.custom_bg_rgb != custom_bg_rgb {
            let inline_changed = self.inline_mode != inline;
            self.inline_mode = inline;
            self.custom_bg = next_bg;
            self.custom_bg_rgb = custom_bg_rgb;
            if inline_changed {
                self.toggled.clear();
                if inline {
                    expand_table_details(&mut self.parsed.blocks);
                } else {
                    self.parsed = winc_preview::markdown::parse(&self.source_text);
                }
            }
            self.layout_key = None;
        }
    }

    pub fn set_custom_bg(&mut self, custom_bg_rgb: Option<u32>) {
        if self.custom_bg_rgb != custom_bg_rgb {
            self.custom_bg = custom_bg_rgb.map(Color::hex);
            self.custom_bg_rgb = custom_bg_rgb;
            self.layout_key = None;
        }
    }

    pub fn invalidate_layout(&mut self) {
        self.layout_key = None;
    }

    pub fn measure_height(
        &mut self,
        frame: &mut Frame<'_>,
        width: f32,
        font_size: f32,
        palette: &Palette,
    ) -> f32 {
        let saved_area = self.last_area;
        let area = Rect::new(0.0, 0.0, width.max(120.0), 1.0);
        self.ensure_layout(frame, area, font_size, palette);
        if saved_area.w > 0.0 && saved_area.h > 1.0 {
            self.last_area = saved_area;
        }
        self.total_height.ceil()
    }

    pub fn set_scroll_y(&mut self, scroll_y: f32) {
        self.scroll_y = scroll_y.max(0.0);
    }

    pub fn clear_selection(&mut self) {
        self.selection = None;
        self.selecting = false;
    }

    pub fn hscroll_only(&mut self, dx: f32, mouse: Option<(f32, f32)>) -> bool {
        if dx.abs() <= 0.1 {
            return false;
        }
        let Some((mx, my)) = mouse else {
            return false;
        };
        for block_idx in 0..self.blocks.len() {
            let base_y = self.last_area.y + self.tops[block_idx] - self.scroll_y;
            for (si, sc) in self.blocks[block_idx].scrolls.iter().enumerate() {
                let max_sx = sc.max();
                if max_sx <= 1.0 {
                    continue;
                }
                let screen_r = Rect::new(
                    self.last_column_x + sc.rect.x,
                    base_y + sc.rect.y,
                    sc.rect.w,
                    sc.rect.h,
                );
                if screen_r.contains(mx, my) {
                    let entry = self.hscroll.entry((block_idx, si)).or_insert(0.0);
                    *entry = (*entry + dx).clamp(0.0, max_sx);
                    return true;
                }
            }
        }
        false
    }

    pub(crate) fn needs_layout(&self, area: Rect, font_size: f32, palette: &Palette) -> bool {
        let base = if self.inline_mode {
            font_size.clamp(11.0, 24.0)
        } else {
            (font_size * (16.0 / 13.0)).clamp(12.0, 28.0)
        };
        let col_w = if self.inline_mode {
            area.w.max(120.0)
        } else {
            let pad = if area.w >= 640.0 { PAD_WIDE } else { PAD_NARROW };
            (area.w - pad * 2.0).clamp(160.0, MAX_WIDTH)
        };
        let key = LayoutKey {
            width_bits: col_w.to_bits(),
            base_bits: base.to_bits(),
            dark: palette.dark,
            inline_mode: self.inline_mode,
            custom_bg: self.custom_bg_rgb,
            parse_rev: self.parsed_revision,
            toggle_hash: self.toggle_hash(),
            images_rev: self.images_rev,
        };
        self.layout_key.as_ref() != Some(&key) || self.last_area != area
    }

    pub(crate) fn ensure_layout(
        &mut self,
        frame: &mut Frame<'_>,
        area: Rect,
        font_size: f32,
        palette: &Palette,
    ) {
        let base = if self.inline_mode {
            font_size.clamp(11.0, 24.0)
        } else {
            (font_size * (16.0 / 13.0)).clamp(12.0, 28.0)
        };
        let (col_x, col_w, pad_top, pad_bottom) = if self.inline_mode {
            (area.x, area.w.max(120.0), 2.0, 4.0)
        } else {
            let pad = if area.w >= 640.0 { PAD_WIDE } else { PAD_NARROW };
            let cw = (area.w - pad * 2.0).clamp(160.0, MAX_WIDTH);
            let cx = area.x + ((area.w - cw) * 0.5).max(pad);
            (cx, cw, PAD_Y, PAD_Y)
        };
        self.last_area = area;
        self.last_column_x = col_x;
        self.last_column_w = col_w;

        let key = LayoutKey {
            width_bits: col_w.to_bits(),
            base_bits: base.to_bits(),
            dark: palette.dark,
            inline_mode: self.inline_mode,
            custom_bg: self.custom_bg_rgb,
            parse_rev: self.parsed_revision,
            toggle_hash: self.toggle_hash(),
            images_rev: self.images_rev,
        };
        if self.layout_key.as_ref() == Some(&key) {
            return;
        }

        let surface_bg = self.custom_bg.unwrap_or(palette.background);

        // Run up to 2 passes if inline local images are discovered on the first pass.
        for _pass in 0..2 {
            let colors = TypesetColors::new(
                palette.text,
                palette.text_muted,
                palette.accent,
                palette.dark,
            );
            let token_fn = |kind| palette.token(kind);
            let base_dir = self.base_dir.clone();
            let embedded_keys: HashSet<String> = self.embedded_media.keys().cloned().collect();
            let image_path_fn = move |raw: &str| -> Option<PathBuf> {
                let trimmed = raw.trim();
                if trimmed.is_empty()
                    || trimmed.starts_with("http://")
                    || trimmed.starts_with("https://")
                    || trimmed.starts_with("data:")
                {
                    return None;
                }
                if embedded_keys.contains(trimmed) {
                    return Some(PathBuf::from(format!("__embedded__/{trimmed}")));
                }
                let decoded = percent_decode(trimmed);
                let p = PathBuf::from(&decoded);
                if p.is_absolute() {
                    return Some(p);
                }
                base_dir.as_ref().map(|b| b.join(p))
            };

            let mut blocks = Vec::with_capacity(self.parsed.blocks.len());
            let mut tops = Vec::with_capacity(self.parsed.blocks.len());
            let mut starts = Vec::with_capacity(self.parsed.blocks.len());
            let mut headings = Vec::new();
            let mut seen_hashes: HashMap<u64, u32> = HashMap::new();
            let mut y = pad_top;
            let mut prev_bottom = 0.0f32;
            let mut total_chars = 0usize;
            let mut wanted_all = Vec::new();

            for (idx, block) in self.parsed.blocks.iter().enumerate() {
                let (top_m, bot_m) = margins(block, base, false);
                if idx > 0 {
                    y += prev_bottom.max(top_m);
                }

                let block_hash = {
                    let mut h = std::collections::hash_map::DefaultHasher::new();
                    block.hash(&mut h);
                    h.finish()
                };
                let repeat = {
                    let entry = seen_hashes.entry(block_hash).or_default();
                    let cur = *entry;
                    *entry += 1;
                    cur
                };

                let mut cx = Cx {
                    frame,
                    base,
                    token: &token_fn,
                    surface: surface_bg,
                    accent: palette.accent,
                    colors,
                    dark: palette.dark,
                    images: &self.images,
                    image_path: &image_path_fn,
                    wanted: Vec::new(),
                    memo: &mut self.memo,
                    toggled: &self.toggled,
                    text: String::new(),
                    chars: 0,
                    raw: None,
                    cell: None,
                    preedit: false,
                    line_numbers: !self.inline_mode,
                    tall: f32::INFINITY,
                    repeat,
                    toggles: HashMap::new(),
                    bleed: (0.0, 0.0),
                };

                let env = Env {
                    color: palette.text,
                    depth: 0,
                };
                let mut out = Out::default();
                let flow_h = crate::markdown_layout::layout_block_strict(&mut cx, block, 0.0, 0.0, col_w, env, &mut out);
                wanted_all.append(&mut cx.wanted);

                if let Block::Heading(level, _) = block {
                    headings.push(HeadingMark {
                        level: *level,
                        y,
                    });
                }

                let text_box = cx.text.into_boxed_str();
                let chars = cx.chars;
                let mut laid = LaidBlock::new(
                    flow_h,
                    out.items,
                    out.anchors,
                    text_box,
                    chars,
                    Vec::new().into_boxed_slice(),
                );
                laid.scrolls = out.scrolls;
                laid.preview = out.preview;

                tops.push(y);
                starts.push(total_chars);
                total_chars += chars + 1;
                y += flow_h;
                prev_bottom = bot_m;
                blocks.push(laid);
            }

            if !wanted_all.is_empty() && self.load_wanted_images(wanted_all) {
                continue;
            }

            self.blocks = blocks;
            self.tops = tops;
            self.starts = starts;
            self.headings = headings;
            self.total_chars = total_chars;
            self.total_height = y + pad_bottom;
            if !self.inline_mode && area.h > 1.0 {
                let max_scroll = (self.total_height - area.h).max(0.0);
                self.scroll_y = self.scroll_y.clamp(0.0, max_scroll);
            }
            self.layout_key = Some(LayoutKey {
                images_rev: self.images_rev,
                ..key
            });
            break;
        }
    }

    /// Recomputes cached search matches across laid-out blocks when query, options,
    /// or layout change.
    fn update_search_matches(&mut self, spec: &MarkdownSearchSpec) {
        let key = MarkdownSearchCacheKey {
            layout_key: self.layout_key.clone(),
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
        self.block_match_ranges.clear();
        self.block_match_ranges.resize(self.blocks.len(), 0..0);
        self.search_has_error = false;

        if spec.query.is_empty() {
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

        if self.blocks.is_empty() {
            return;
        }

        for (block_idx, block) in self.blocks.iter().enumerate() {
            let range_start = self.search_matches.len();
            let block_text = block.text.as_ref();
            if !block_text.is_empty() {
                let mut byte_cursor = 0usize;
                let mut char_cursor = 0usize;
                let _ = matcher.find_all(block_text, |s, e| {
                    char_cursor += block_text[byte_cursor..s].chars().count();
                    let char_start = char_cursor;
                    char_cursor += block_text[s..e].chars().count();
                    let char_end = char_cursor;
                    byte_cursor = e;
                    self.search_matches.push(MarkdownSearchMatch {
                        block_idx,
                        char_start,
                        char_end,
                    });
                    ControlFlow::Continue(())
                });
            }
            self.block_match_ranges[block_idx] = range_start..self.search_matches.len();
        }
    }

    /// Returns the number of rendered matches in the laid-out Markdown blocks.
    pub fn search_match_count(&mut self, spec: &MarkdownSearchSpec) -> usize {
        self.update_search_matches(spec);
        self.search_matches.len()
    }

    /// Returns the last computed search match count without mutating layout/cache.
    pub fn cached_search_match_count(&self) -> usize {
        self.search_matches.len()
    }

    /// Returns whether the last search query failed to compile (e.g., invalid regex).
    pub fn cached_search_has_error(&self) -> bool {
        self.search_has_error
    }

    /// Returns the logical vertical range `(y, height)` for a match without mutating scroll state.
    fn match_vertical_span(&self, match_index: usize) -> Option<(f32, f32)> {
        let found = *self.search_matches.get(match_index)?;
        let block = self.blocks.get(found.block_idx)?;
        let block_top = *self.tops.get(found.block_idx)?;
        for item in &block.items {
            let Item::Text {
                baseline,
                size,
                span: Some(sp),
                ..
            } = item
            else {
                continue;
            };
            let sp_len = sp.advances.len();
            if found.char_end <= sp.start || found.char_start >= sp.start + sp_len {
                continue;
            }
            let h = (*size * 1.4).max(16.0);
            let y = block_top + (*baseline - *size).max(0.0);
            return Some((y, h));
        }
        Some((block_top, block.height.clamp(16.0, 28.0)))
    }

    /// Picks the nearest match relative to the current viewport scroll position.
    pub fn first_search_match_near_viewport(
        &mut self,
        spec: &MarkdownSearchSpec,
        backwards: bool,
    ) -> Option<usize> {
        self.update_search_matches(spec);
        let count = self.search_matches.len();
        if count == 0 {
            return None;
        }
        if self.inline_mode || self.last_area.h <= 1.0 {
            return Some(if backwards { count - 1 } else { 0 });
        }
        if backwards {
            let bottom = self.scroll_y + self.last_area.h - 4.0;
            for idx in (0..count).rev() {
                if let Some((y, _)) = self.match_vertical_span(idx)
                    && y <= bottom
                {
                    return Some(idx);
                }
            }
            Some(count - 1)
        } else {
            let top = self.scroll_y + 4.0;
            for idx in 0..count {
                if let Some((y, h)) = self.match_vertical_span(idx)
                    && y + h >= top
                {
                    return Some(idx);
                }
            }
            Some(0)
        }
    }

    /// Reveals `match_index` both horizontally (inside wide code/table scrollers) and
    /// vertically in standalone Markdown preview mode, keeping clearance below the
    /// floating Find bar.
    pub fn scroll_to_search_match(&mut self, spec: &MarkdownSearchSpec, match_index: usize) -> bool {
        let Some(rect) = self.search_match_rect(spec, match_index) else {
            return false;
        };
        if self.inline_mode {
            return true;
        }
        let area_h = self.last_area.h;
        if area_h > 1.0 {
            let max_scroll = (self.total_height - area_h).max(0.0);
            let top_safe = (area_h * 0.16).clamp(60.0, 96.0);
            let bottom_safe = (area_h * 0.14).clamp(36.0, 72.0);
            let above_safe = rect.y < self.scroll_y + top_safe && self.scroll_y > 0.5;
            let below_safe =
                rect.y + rect.h > self.scroll_y + area_h - bottom_safe && self.scroll_y < max_scroll - 0.5;
            let off_screen = rect.y < self.scroll_y || rect.y + rect.h > self.scroll_y + area_h;
            if above_safe || below_safe || off_screen {
                let target_offset = if area_h < 140.0 {
                    ((area_h - rect.h) * 0.5).max(0.0)
                } else {
                    (area_h * 0.34).max(72.0).min((area_h - rect.h - 20.0).max(56.0))
                };
                self.scroll_y = (rect.y - target_offset).clamp(0.0, max_scroll);
            }
        }
        true
    }

    /// Maps a source Markdown byte offset (plus occurrence index within its block) to the
    /// corresponding rendered match index, used for Split mode and Source -> Preview sync.
    pub fn match_index_for_source_offset(
        &mut self,
        spec: &MarkdownSearchSpec,
        source_byte_offset: usize,
        occurrence_in_block: usize,
    ) -> Option<usize> {
        self.update_search_matches(spec);
        if self.search_matches.is_empty()
            || self.is_latex
            || self.read_only_converted
            || self.parsed.ranges.is_empty()
        {
            return None;
        }
        let block_idx = self
            .parsed
            .ranges
            .iter()
            .position(|span| span.start <= source_byte_offset && source_byte_offset < span.end)
            .or_else(|| {
                self.parsed
                    .ranges
                    .iter()
                    .rposition(|span| span.start <= source_byte_offset)
            })?;
        let range = self.block_match_ranges.get(block_idx)?;
        if range.is_empty() {
            return None;
        }
        Some(range.start + occurrence_in_block.min(range.len() - 1))
    }

    /// Returns the source byte range and within-block occurrence index for a rendered match,
    /// used when switching from Preview mode to Source/Split mode.
    pub fn source_anchor_for_match(&self, match_index: usize) -> Option<(Range<usize>, usize)> {
        if self.is_latex || self.read_only_converted {
            return None;
        }
        let found = *self.search_matches.get(match_index)?;
        let source_range = self.parsed.ranges.get(found.block_idx)?.clone();
        let block_matches = self.block_match_ranges.get(found.block_idx)?;
        let occurrence = match_index.saturating_sub(block_matches.start);
        Some((source_range, occurrence))
    }

    /// Returns the parsed source byte range of the block enclosing `source_byte_offset`.
    pub fn source_block_range_at(&self, source_byte_offset: usize) -> Option<Range<usize>> {
        if self.is_latex || self.read_only_converted || self.parsed.ranges.is_empty() {
            return None;
        }
        let block_idx = self
            .parsed
            .ranges
            .iter()
            .position(|span| span.start <= source_byte_offset && source_byte_offset < span.end)
            .or_else(|| {
                self.parsed
                    .ranges
                    .iter()
                    .rposition(|span| span.start <= source_byte_offset)
            })?;
        self.parsed.ranges.get(block_idx).cloned()
    }

    /// Returns the logical rect (in inline document coordinates) for the given match
    /// index, horizontally revealing it inside wide code/table scrollers if needed.
    pub fn search_match_rect(
        &mut self,
        spec: &MarkdownSearchSpec,
        match_index: usize,
    ) -> Option<Rect> {
        self.update_search_matches(spec);
        let found = *self.search_matches.get(match_index)?;
        let block = self.blocks.get(found.block_idx)?;
        let block_top = *self.tops.get(found.block_idx)?;

        for (item_idx, item) in block.items.iter().enumerate() {
            let Item::Text {
                x,
                baseline,
                size,
                span: Some(sp),
                ..
            } = item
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

            let item_u32 = item_idx as u32;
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
                    .get(&(found.block_idx, si))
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
                self.hscroll.insert((found.block_idx, si), sx);
                dx = -sx;
            }

            let h = (*size * 1.4).max(16.0);
            let y = block_top + (*baseline - *size).max(0.0);
            return Some(Rect::new(
                self.last_column_x + x0 + dx,
                y,
                (x1 - x0).max(4.0),
                h,
            ));
        }

        Some(Rect::new(
            self.last_column_x,
            block_top,
            4.0,
            block.height.clamp(16.0, 28.0),
        ))
    }

    /// Renders the Winc Markdown preview into `area`.
    pub fn render(
        &mut self,
        frame: &mut Frame<'_>,
        area: Rect,
        font_size: f32,
        palette: &Palette,
        mouse: Option<(f32, f32)>,
        search: &MarkdownSearchSpec,
    ) {
        let surface_bg = self.custom_bg.unwrap_or(palette.background);
        frame.rect(area, surface_bg);
        self.ensure_layout(frame, area, font_size, palette);
        self.update_search_matches(search);

        self.hits.clear();
        self.hovered_code_index = None;
        let col_x = self.last_column_x;
        let col_clip = Rect::new(col_x - 2.0, area.y, self.last_column_w + 4.0, area.h).intersect(area);
        let scroll_y = self.scroll_y;
        let scale = frame.scale();
        let view_top = scroll_y;
        let view_bottom = scroll_y + area.h;

        let selection = self.selection.map(|(a, b)| if a <= b { (a, b) } else { (b, a) });
        let active_match = search.active_match;

        let mut visible_indices = Vec::new();
        let mut hovered_code_btn: Option<(Rect, Arc<str>)> = None;

        frame.within(area, |frame| {
            // Paint each visible laid block.
            for block_idx in 0..self.blocks.len() {
                let top = self.tops[block_idx];
                let height = self.blocks[block_idx].height;
                if top + height < view_top - 40.0 || top > view_bottom + 40.0 {
                    continue;
                }
                let base_y = area.y + top - scroll_y;
                let block_start_char = self.starts[block_idx];

                visible_indices.clear();
                self.blocks[block_idx].visible(
                    (view_top - top).max(0.0) - 40.0,
                    (view_bottom - top) + 40.0,
                    &mut visible_indices,
                );

                // Precompute horizontal scroll offsets for scrollers in this block.
                let scroll_count = self.blocks[block_idx].scrolls.len();
                let mut scroller_offsets: Vec<(Rect, f32, f32, std::ops::Range<u32>)> =
                    Vec::with_capacity(scroll_count);
                for (si, sc) in self.blocks[block_idx].scrolls.iter().enumerate() {
                    let max_sx = sc.max();
                    let sx = self
                        .hscroll
                        .get(&(block_idx, si))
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

                // Cached search matches for text items in this block.
                let block_match_range = self
                    .block_match_ranges
                    .get(block_idx)
                    .cloned()
                    .unwrap_or(0..0);

                for &item_idx_u32 in &visible_indices {
                    let item_idx = item_idx_u32 as usize;
                    let (dx, item_clip) = scroller_offsets
                        .iter()
                        .find(|(_, _, _, range)| range.contains(&item_idx_u32))
                        .map(|(r, sx, _, _)| (-*sx, r.intersect(col_clip)))
                        .unwrap_or((0.0, col_clip));

                    if item_clip.w <= 0.0 || item_clip.h <= 0.0 {
                        continue;
                    }

                    match &self.blocks[block_idx].items[item_idx] {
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

                            // Selection & search highlight behind text.
                            if let Some(sp) = span {
                                let sp_len = sp.advances.len();
                                let item_c0 = block_start_char + sp.start;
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
                                    let (m0, m1) = (found.char_start, found.char_end);
                                    if m1 > sp.start && m0 < sp.start + sp_len {
                                        let l0 = m0.saturating_sub(sp.start);
                                        let l1 = (m1 - sp.start).min(sp_len);
                                        let x0 = sx
                                            + measure_prefix(frame, *font, *faux, *size, text, l0);
                                        let x1 = sx
                                            + measure_prefix(frame, *font, *faux, *size, text, l1);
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
                                *font,
                                *faux,
                                *size,
                                sx,
                                sy,
                                text,
                                *color,
                                item_clip,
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
                                        if pixels.len() >= 4 {
                                            pixels.pop();
                                        }
                                        pixels.insert(0, rendered.clone());
                                        Some(rendered)
                                    });
                                if let Some(px) = cached {
                                    frame.pixels_scaled(r, px.width, px.height, &px.rgba, item_clip);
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
                                self.hits.push(HitTarget::Link {
                                    rect: r,
                                    url: url.clone(),
                                });
                            }
                        }
                        Item::Check { rect, source, .. } => {
                            let r = Rect::new(
                                col_x + rect.x + dx,
                                base_y + rect.y,
                                rect.w,
                                rect.h,
                            )
                            .intersect(item_clip);
                            if r.w > 0.0 && r.h > 0.0 {
                                self.hits.push(HitTarget::Check {
                                    rect: r,
                                    block_index: block_idx,
                                    source_offset: *source,
                                });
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
                                self.hovered_code_index = Some(block_idx);
                                let btn_w = 48.0;
                                let btn_h = 22.0;
                                let btn = Rect::new(
                                    r.right() - btn_w - 8.0,
                                    (r.y + 8.0).max(area.y + 6.0).min(r.bottom() - btn_h - 6.0),
                                    btn_w,
                                    btn_h,
                                );
                                if btn.y >= r.y && btn.bottom() <= r.bottom() {
                                    hovered_code_btn = Some((btn, text.clone()));
                                }
                            }
                        }
                        Item::Spot { .. } | Item::Table { .. } => {}
                    }
                }

                // Draw horizontal scrollbars under wide tables.
                for (screen_rect, sx, max_sx, _) in &scroller_offsets {
                    if *max_sx <= 1.0 {
                        continue;
                    }
                    let bar_y = screen_rect.bottom() - SCROLL_BAR_ROOM + 3.0;
                    let track_w = screen_rect.w;
                    let thumb_w = ((track_w / (track_w + *max_sx)) * track_w).clamp(24.0, track_w);
                    let thumb_x = screen_rect.x + (*sx / *max_sx) * (track_w - thumb_w);
                    frame.rounded(
                        Rect::new(thumb_x, bar_y, thumb_w, 4.0),
                        palette.scrollbar_thumb,
                        2.0,
                    );
                }
            }

            // Draw hovered code block Copy pill button (matches upstream Winc).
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
                self.hits.push(HitTarget::CodeCopy {
                    rect: btn,
                    text: code_text,
                });
            }

            // Draw subtle left-margin Winc TOC indicator bars when there is room (standalone mode only).
            if !self.inline_mode && self.headings.len() >= 2 && (col_x - area.x) >= 36.0 {
                let toc_x = area.x + 12.0;
                let max_bars = ((area.h - 48.0) / 10.0).floor().max(1.0) as usize;
                let count = self.headings.len().min(max_bars);
                let block_h = (count as f32) * 10.0;
                let start_y = area.y + ((area.h - block_h) * 0.5).max(24.0);

                // Find active heading closest above the top of viewport.
                let active_idx = self
                    .headings
                    .iter()
                    .rposition(|h| h.y <= scroll_y + 80.0)
                    .unwrap_or(0);

                for (i, h) in self.headings.iter().take(count).enumerate() {
                    let bar_w = match h.level {
                        1 => 18.0,
                        2 => 13.0,
                        3 => 9.0,
                        _ => 6.0,
                    };
                    let by = start_y + (i as f32) * 10.0;
                    let hit_r = Rect::new(toc_x - 4.0, by - 3.0, 26.0, 9.0);
                    let hovered = mouse.is_some_and(|(mx, my)| hit_r.contains(mx, my));
                    let color = if hovered || i == active_idx {
                        palette.text_muted
                    } else {
                        palette.text_dim.alpha(0.45)
                    };
                    frame.rounded(Rect::new(toc_x, by, bar_w, 2.5), color, 1.25);
                    self.hits.push(HitTarget::TocBar {
                        rect: hit_r,
                        target_y: h.y,
                    });
                }
            }

            // Vertical overlay scrollbar and search match markers (standalone mode only).
            if !self.inline_mode && self.total_height > area.h + 1.0 {
                if !self.search_matches.is_empty() && area.h > 12.0 {
                    let denom = self.total_height.max(1.0);
                    let tick_x = area.right() - SCROLLBAR_W - 2.5;
                    let mut last_bucket = i32::MIN;
                    for (idx, found) in self.search_matches.iter().enumerate() {
                        if active_match == Some(idx) {
                            continue;
                        }
                        let Some(&block_top) = self.tops.get(found.block_idx) else {
                            continue;
                        };
                        let y = area.y + ((block_top / denom) * (area.h - 4.0)).clamp(2.0, area.h - 4.0);
                        let bucket = (y * 0.5).round() as i32;
                        if bucket != last_bucket {
                            last_bucket = bucket;
                            frame.rounded(
                                Rect::new(tick_x, y, 6.0, 2.0),
                                palette.search_current_border.alpha(0.45),
                                1.0,
                            );
                        }
                    }
                    if let Some(active_idx) = active_match
                        && let Some((match_y, _)) = self.match_vertical_span(active_idx)
                    {
                        let y = area.y + ((match_y / denom) * (area.h - 5.0)).clamp(2.0, area.h - 5.0);
                        frame.rounded(
                            Rect::new(tick_x - 1.5, y, 8.0, 3.0),
                            palette.search_current_border,
                            1.5,
                        );
                    }
                }
                let max_scroll = (self.total_height - area.h).max(1.0);
                let thumb_h = ((area.h / self.total_height) * area.h).clamp(28.0, area.h - 8.0);
                let thumb_y = area.y + (scroll_y / max_scroll) * (area.h - thumb_h);
                frame.rounded(
                    Rect::new(area.right() - SCROLLBAR_W - 2.0, thumb_y, 5.0, thumb_h),
                    palette.scrollbar_thumb,
                    2.5,
                );
            }
        });
    }

    pub fn scroll(&mut self, dx: f32, dy: f32, mouse: Option<(f32, f32)>) {
        // Horizontal scroll over a wide table scroller.
        if dx.abs() > 0.1
            && let Some((mx, my)) = mouse
        {
            for block_idx in 0..self.blocks.len() {
                let base_y = self.last_area.y + self.tops[block_idx] - self.scroll_y;
                for (si, sc) in self.blocks[block_idx].scrolls.iter().enumerate() {
                    let max_sx = sc.max();
                    if max_sx <= 1.0 {
                        continue;
                    }
                    let screen_r = Rect::new(
                        self.last_column_x + sc.rect.x,
                        base_y + sc.rect.y,
                        sc.rect.w,
                        sc.rect.h,
                    );
                    if screen_r.contains(mx, my) {
                        let entry = self.hscroll.entry((block_idx, si)).or_insert(0.0);
                        *entry = (*entry + dx).clamp(0.0, max_sx);
                        return;
                    }
                }
            }
        }
        let max_scroll = (self.total_height - self.last_area.h).max(0.0);
        self.scroll_y = (self.scroll_y + dy).clamp(0.0, max_scroll);
    }

    pub fn cursor_at(&self, x: f32, y: f32) -> WincCursorKind {
        for hit in self.hits.iter().rev() {
            let r = match hit {
                HitTarget::Link { rect, .. }
                | HitTarget::Check { rect, .. }
                | HitTarget::CodeCopy { rect, .. }
                | HitTarget::TocBar { rect, .. } => rect,
            };
            if r.contains(x, y) {
                return WincCursorKind::PointingHand;
            }
        }
        WincCursorKind::IBeam
    }

    #[cfg(test)]
    pub(crate) fn link_rect_matching(&self, predicate: impl Fn(&str) -> bool) -> Option<Rect> {
        self.hits.iter().find_map(|hit| match hit {
            HitTarget::Link { rect, url } if predicate(url) => Some(*rect),
            _ => None,
        })
    }

    /// Handles a mouse-down inside the Markdown preview area.
    /// Returns an optional checkbox source byte offset to toggle in the backing Document,
    /// and/or an action for the host app.
    pub fn mouse_down(
        &mut self,
        x: f32,
        y: f32,
        shift: bool,
        click_count: u32,
    ) -> (Option<usize>, Option<PendingAction>) {
        // Check interactive hits first (topmost first). Regular links inside <summary>
        // must take priority over the enclosing full-row <details> disclosure link.
        let mut details_toggle_id: Option<Option<u64>> = None;
        for hit in self.hits.clone().into_iter().rev() {
            match hit {
                HitTarget::CodeCopy { rect, text } if rect.contains(x, y) => {
                    return (
                        None,
                        Some(PendingAction {
                            kind: WincActionKind::CopiedText,
                            payload: text.to_string(),
                        }),
                    );
                }
                HitTarget::TocBar { rect, target_y } if rect.contains(x, y) => {
                    let max_scroll = (self.total_height - self.last_area.h).max(0.0);
                    self.scroll_y = (target_y - PAD_Y).clamp(0.0, max_scroll);
                    return (None, None);
                }
                HitTarget::Check {
                    rect,
                    block_index,
                    source_offset,
                } if rect.contains(x, y) => {
                    if !self.read_only_converted
                        && !self.is_latex
                        && let Some(span) = self.parsed.ranges.get(block_index)
                    {
                        return (Some(span.start + source_offset as usize), None);
                    }
                    return (None, None);
                }
                HitTarget::Link { rect, url } if rect.contains(x, y) => {
                    if let Some(id_str) = url.strip_prefix(DETAILS) {
                        if details_toggle_id.is_none() {
                            details_toggle_id = Some(u64::from_str_radix(id_str, 16).ok());
                        }
                        continue;
                    }
                    if let Some(anchor) = url.strip_prefix('#') {
                        self.scroll_to_anchor(anchor);
                        return (None, None);
                    }
                    if url.starts_with("http://")
                        || url.starts_with("https://")
                        || url.starts_with("mailto:")
                    {
                        return (
                            None,
                            Some(PendingAction {
                                kind: WincActionKind::OpenUrl,
                                payload: url.to_string(),
                            }),
                        );
                    }
                    // Local relative, absolute, or `file://` link -> open in file preview.
                    let stripped = url.strip_prefix("file://").unwrap_or(&url);
                    let clean = stripped.split('#').next().unwrap_or(stripped);
                    let decoded = percent_decode(clean);
                    let path = PathBuf::from(&decoded);
                    let resolved = if path.is_absolute() {
                        path
                    } else if let Some(ref base) = self.base_dir {
                        base.join(path)
                    } else {
                        path
                    };
                    return (
                        None,
                        Some(PendingAction {
                            kind: WincActionKind::OpenFile,
                            payload: resolved.to_string_lossy().into_owned(),
                        }),
                    );
                }
                _ => {}
            }
        }
        if let Some(parsed_id) = details_toggle_id {
            if let Some(id) = parsed_id {
                if !self.toggled.remove(&id) {
                    self.toggled.insert(id);
                }
                self.layout_key = None;
            }
            return (None, None);
        }

        // Text selection in Markdown preview.
        if let Some(pos) = self.hit_char_pos(x, y) {
            if click_count >= 3 {
                let (s, e) = self.block_bounds_at(pos);
                self.selection = Some((s, e));
                self.selecting = false;
            } else if click_count == 2 {
                let (s, e) = self.word_bounds_at(pos);
                self.selection = Some((s, e));
                self.selecting = false;
            } else if shift && let Some((anchor, _)) = self.selection {
                self.selection = Some((anchor, pos));
                self.selecting = true;
            } else {
                self.selection = Some((pos, pos));
                self.selecting = true;
            }
            self.last_cursor_source_line = self.source_line_for_selection();
        } else {
            self.selection = None;
            self.selecting = false;
            self.last_cursor_source_line = self
                .hit_char_pos_clamped(x, y)
                .and_then(|pos| self.source_line_for_char_pos(pos, None));
        }
        (None, None)
    }

    pub fn mouse_drag(&mut self, x: f32, y: f32) {
        if !self.selecting {
            return;
        }
        if let Some(pos) = self.hit_char_pos_clamped(x, y)
            && let Some((anchor, _)) = self.selection
        {
            self.selection = Some((anchor, pos));
            self.last_cursor_source_line = self.source_line_for_selection();
        }
    }

    pub fn source_text(&self) -> &str {
        &self.source_text
    }

    /// Resolves the 1-based source Markdown line for the active caret/selection
    /// (or the most recently clicked position in the preview).
    pub fn cursor_source_line(&self) -> Option<usize> {
        self.source_line_for_selection()
            .or(self.last_cursor_source_line)
    }

    fn source_line_for_selection(&self) -> Option<usize> {
        let (a, b) = self.selection?;
        let selected_hint = if a != b {
            let (s, e) = if a <= b { (a, b) } else { (b, a) };
            Some((s, e))
        } else {
            None
        };
        self.source_line_for_char_pos(b, selected_hint)
    }

    fn source_line_for_char_pos(
        &self,
        pos: usize,
        selection_range: Option<(usize, usize)>,
    ) -> Option<usize> {
        if self.is_latex
            || self.read_only_converted
            || self.blocks.is_empty()
            || self.starts.is_empty()
        {
            return None;
        }
        let bi = self
            .starts
            .partition_point(|&start| start <= pos)
            .saturating_sub(1)
            .min(self.blocks.len() - 1);
        let span = self.parsed.ranges.get(bi)?;
        let src_len = self.source_text.len();
        let start_byte = span.start.min(src_len);
        let end_byte = span.end.min(src_len).max(start_byte);

        let block_start_line =
            1 + self.source_text[..start_byte].bytes().filter(|&b| b == b'\n').count();
        let block_source = &self.source_text[start_byte..end_byte];
        let source_lines: Vec<&str> = block_source.split('\n').collect();
        if source_lines.len() <= 1 {
            return Some(block_start_line);
        }

        let block = &self.blocks[bi];
        let b0 = self.starts[bi];
        let local_char = pos.saturating_sub(b0).min(block.chars);

        // Extract a snippet from the rendered block around `pos` (preferring the
        // selected slice within this block if available) to pinpoint the exact line.
        let query_snippet: String = if let Some((sel_s, sel_e)) = selection_range {
            let ls = sel_s.saturating_sub(b0).min(block.chars);
            let le = sel_e.saturating_sub(b0).min(block.chars);
            if le > ls {
                let raw: String = block.text.chars().skip(ls).take(le - ls).collect();
                let picked = if pos >= sel_e {
                    raw.lines().rev().find(|l| !l.trim().is_empty())
                } else {
                    raw.lines().find(|l| !l.trim().is_empty())
                };
                picked.unwrap_or("").trim().to_owned()
            } else {
                String::new()
            }
        } else {
            String::new()
        };

        let line_query = if !query_snippet.is_empty() {
            query_snippet
        } else {
            // Take the rendered line containing `local_char` in `block.text`.
            let byte_idx = block
                .text
                .char_indices()
                .nth(local_char)
                .map(|(i, _)| i)
                .unwrap_or(block.text.len());
            let line_start = block.text[..byte_idx]
                .rfind('\n')
                .map(|i| i + 1)
                .unwrap_or(0);
            let line_end = block.text[byte_idx..]
                .find('\n')
                .map(|i| byte_idx + i)
                .unwrap_or(block.text.len());
            block.text[line_start..line_end].trim().to_owned()
        };

        if !line_query.is_empty() {
            if let Some(rel_idx) = source_lines.iter().position(|l| l.contains(&line_query)) {
                return Some(block_start_line + rel_idx);
            }
            let stripped_query = strip_inline_md_markers(&line_query);
            if !stripped_query.is_empty()
                && let Some(rel_idx) = source_lines
                    .iter()
                    .position(|l| strip_inline_md_markers(l).contains(&stripped_query))
            {
                return Some(block_start_line + rel_idx);
            }
        }

        // Proportional fallback within multi-line block.
        let frac = (local_char as f64 / block.chars.max(1) as f64).clamp(0.0, 1.0);
        let rel_idx = ((frac * (source_lines.len().saturating_sub(1)) as f64).round() as usize)
            .min(source_lines.len() - 1);
        Some(block_start_line + rel_idx)
    }

    pub fn mouse_up(&mut self) {
        self.selecting = false;
    }

    pub fn select_all(&mut self) {
        if self.total_chars > 0 {
            self.selection = Some((0, self.total_chars));
        }
    }

    pub fn selected_text(&self) -> Option<String> {
        let (a, b) = self.selection?;
        let (s, e) = if a <= b { (a, b) } else { (b, a) };
        if s == e {
            return None;
        }
        let mut out = String::new();
        for (i, block) in self.blocks.iter().enumerate() {
            let b0 = self.starts[i];
            let b1 = b0 + block.chars;
            if e <= b0 || s >= b1 + 1 {
                continue;
            }
            if !out.is_empty() {
                out.push('\n');
            }
            let local_s = s.saturating_sub(b0);
            let local_e = e.saturating_sub(b0).min(block.chars);
            for ch in block.text.chars().skip(local_s).take(local_e - local_s) {
                out.push(ch);
            }
        }
        (!out.is_empty()).then_some(out)
    }

    fn scroll_to_anchor(&mut self, anchor: &str) {
        let target = anchor.to_lowercase();
        for (i, block) in self.blocks.iter().enumerate() {
            for (id, offset_y) in &block.anchors {
                if id.eq_ignore_ascii_case(&target) {
                    let y = self.tops[i] + *offset_y;
                    let max_scroll = (self.total_height - self.last_area.h).max(0.0);
                    self.scroll_y = (y - PAD_Y).clamp(0.0, max_scroll);
                    return;
                }
            }
        }
    }

    fn hit_char_pos(&self, x: f32, y: f32) -> Option<usize> {
        self.hit_char_pos_inner(x, y, false)
    }

    fn hit_char_pos_clamped(&self, x: f32, y: f32) -> Option<usize> {
        self.hit_char_pos_inner(x, y, true)
    }

    fn hit_char_pos_inner(&self, x: f32, y: f32, clamp_gaps: bool) -> Option<usize> {
        if self.blocks.is_empty() || self.total_chars == 0 {
            return None;
        }
        let doc_y = (y - self.last_area.y) + self.scroll_y;
        let doc_x = x - self.last_column_x;

        if clamp_gaps {
            if let Some(&first_top) = self.tops.first()
                && doc_y < first_top - 4.0
            {
                return Some(0);
            }
            if let (Some(&last_top), Some(last_block)) = (self.tops.last(), self.blocks.last())
                && doc_y > last_top + last_block.height + 4.0
            {
                return Some(self.total_chars);
            }
        }

        let mut best: Option<(f32, usize)> = None;
        let y_pad = if clamp_gaps { 80.0 } else { 18.0 };

        for (bi, block) in self.blocks.iter().enumerate() {
            let top = self.tops[bi];
            if doc_y < top - y_pad || doc_y > top + block.height + y_pad {
                continue;
            }
            let local_y = doc_y - top;
            let b_start = self.starts[bi];
            for (item_idx, item) in block.items.iter().enumerate() {
                if let Item::Text {
                    x: ix,
                    baseline,
                    size,
                    span: Some(sp),
                    ..
                } = item
                {
                    let sp_len = sp.advances.len();
                    if sp_len == 0 {
                        continue;
                    }
                    let dy = (local_y - (*baseline - *size * 0.35)).abs();
                    if !clamp_gaps && dy > *size * 1.25 {
                        continue;
                    }
                    let item_idx_u32 = item_idx as u32;
                    let hscroll_dx = block
                        .scrolls
                        .iter()
                        .enumerate()
                        .find(|(_, sc)| sc.items.contains(&item_idx_u32))
                        .map(|(si, _)| -self.hscroll.get(&(bi, si)).copied().unwrap_or(0.0))
                        .unwrap_or(0.0);

                    let rel_x = doc_x - (*ix + hscroll_dx);
                    let mut col = 0usize;
                    let mut acc = 0.0f32;
                    if rel_x <= 0.0 {
                        col = 0;
                    } else {
                        for (ci, &adv) in sp.advances.iter().enumerate() {
                            if rel_x < acc + adv * 0.5 {
                                col = ci;
                                break;
                            }
                            acc += adv;
                            col = ci + 1;
                        }
                    }
                    let total_w: f32 = sp.advances.iter().sum();
                    let clamped_x = (*ix + hscroll_dx) + rel_x.clamp(0.0, total_w);
                    let x_err = (doc_x - clamped_x).abs();
                    // Weight vertical distance strongly so dragging prefers the exact line.
                    let dist = dy * 8.0 + x_err;
                    let pos = b_start + sp.start + col.min(sp_len);
                    if best.is_none_or(|(d, _)| dist < d) {
                        best = Some((dist, pos));
                    }
                }
            }
        }
        if best.is_some() {
            return best.map(|(_, pos)| pos);
        }
        if clamp_gaps {
            // Find the nearest block vertically when pointer is inside a large gap (e.g. diagram/image).
            let mut nearest_bi = 0usize;
            let mut nearest_d = f32::INFINITY;
            for (bi, block) in self.blocks.iter().enumerate() {
                let top = self.tops[bi];
                let mid = top + block.height * 0.5;
                let d = (doc_y - mid).abs();
                if d < nearest_d {
                    nearest_d = d;
                    nearest_bi = bi;
                }
            }
            let top = self.tops[nearest_bi];
            if doc_y <= top {
                return Some(self.starts[nearest_bi]);
            }
            return Some(self.starts[nearest_bi] + self.blocks[nearest_bi].chars);
        }
        None
    }

    fn block_bounds_at(&self, pos: usize) -> (usize, usize) {
        for (i, block) in self.blocks.iter().enumerate() {
            let b0 = self.starts[i];
            let b1 = b0 + block.chars;
            if pos >= b0 && pos <= b1 {
                return (b0, b1);
            }
        }
        (pos, pos)
    }

    fn word_bounds_at(&self, pos: usize) -> (usize, usize) {
        let mut full = Vec::new();
        for block in &self.blocks {
            full.extend(block.text.chars());
            full.push('\n');
        }
        if pos >= full.len() {
            return (pos, pos);
        }
        let is_word = |c: char| c.is_alphanumeric() || c == '_';
        let mut s = pos;
        let mut e = pos;
        while s > 0 && is_word(full[s - 1]) {
            s -= 1;
        }
        while e < full.len() && is_word(full[e]) {
            e += 1;
        }
        (s, e)
    }
}

// ============================================================================
// Image & SVG Preview (`winc-preview::image` + `winc-preview::svg`)
// ============================================================================

/// Native Winc image & vector SVG renderer state.
pub struct PicturePreview {
    pub is_svg: bool,
    pub base_dir: Option<PathBuf>,
    picture: Option<Arc<Picture>>,
    cached_pixels: Option<Arc<Pixels>>,
    pub error: Option<String>,
    /// `0.0` means auto-fit; positive values are explicit scale factors (1.0 = 100%).
    pub zoom: f32,
    pub pan_x: f32,
    pub pan_y: f32,
    dragging: Option<(f32, f32, f32, f32)>,
    svg_revision: u64,
    last_area: Rect,
}

impl PicturePreview {
    pub fn from_image_path(path: &Path) -> Result<Self, String> {
        let pic = winc_preview::image::load(path)?;
        Ok(Self::from_picture(pic, path.parent().map(Path::to_path_buf)))
    }

    pub fn from_image_bytes(bytes: &[u8]) -> Result<Self, String> {
        let pic = winc_preview::image::load_bytes(bytes)?;
        Ok(Self::from_picture(pic, None))
    }

    pub fn from_rgba(
        width: u32,
        height: u32,
        rgba: Vec<u8>,
        transparent: bool,
        density: u32,
        file_size: u64,
    ) -> Result<Self, String> {
        let expected = (width as usize)
            .checked_mul(height as usize)
            .and_then(|n| n.checked_mul(4))
            .ok_or_else(|| "Image dimensions overflow".to_string())?;
        if width == 0 || height == 0 || rgba.len() != expected {
            return Err("Invalid RGBA image buffer".to_string());
        }
        let pic = Picture {
            width,
            height,
            format: "IMAGE",
            file_size,
            source: winc_preview::image::Source::Raster(Pixels {
                width,
                height,
                rgba,
            }),
            transparent,
            density: density.max(1),
        };
        Ok(Self::from_picture(pic, None))
    }

    fn from_picture(pic: Picture, base_dir: Option<PathBuf>) -> Self {
        Self {
            is_svg: false,
            base_dir,
            picture: Some(Arc::new(pic)),
            cached_pixels: None,
            error: None,
            zoom: 0.0,
            pan_x: 0.0,
            pan_y: 0.0,
            dragging: None,
            svg_revision: 0,
            last_area: Rect::new(0.0, 0.0, 0.0, 0.0),
        }
    }

    pub fn from_svg_text(text: &str, base_dir: Option<PathBuf>, revision: u64) -> Self {
        let (picture, error) = match winc_preview::svg::load(text, base_dir.as_deref(), None) {
            Ok(pic) => (Some(Arc::new(pic)), None),
            Err(err) => (None, Some(err)),
        };
        Self {
            is_svg: true,
            base_dir,
            picture,
            cached_pixels: None,
            error,
            zoom: 0.0,
            pan_x: 0.0,
            pan_y: 0.0,
            dragging: None,
            svg_revision: revision,
            last_area: Rect::new(0.0, 0.0, 0.0, 0.0),
        }
    }

    pub fn sync_svg_source(&mut self, text: &str, revision: u64) {
        if !self.is_svg || self.svg_revision == revision {
            return;
        }
        self.svg_revision = revision;
        self.cached_pixels = None;
        match winc_preview::svg::load(text, self.base_dir.as_deref(), None) {
            Ok(pic) => {
                self.picture = Some(Arc::new(pic));
                self.error = None;
            }
            Err(err) => {
                self.error = Some(err);
            }
        }
    }

    pub fn dimensions(&self) -> (u32, u32) {
        self.picture
            .as_ref()
            .map(|p| (p.width, p.height))
            .unwrap_or((0, 0))
    }

    pub fn effective_zoom(&self) -> f32 {
        let Some(pic) = &self.picture else {
            return 1.0;
        };
        if self.zoom > 0.0 {
            return self.zoom;
        }
        let aw = (self.last_area.w - 48.0).max(32.0);
        let ah = (self.last_area.h - 48.0).max(32.0);
        let density = pic.density.max(1) as f32;
        let lw = (pic.width as f32 / density).max(1.0);
        let lh = (pic.height as f32 / density).max(1.0);
        (aw / lw).min(ah / lh).min(1.0).max(MIN_ZOOM)
    }

    pub fn set_zoom(&mut self, zoom: f32) {
        if zoom <= 0.0 {
            self.zoom = 0.0;
            self.pan_x = 0.0;
            self.pan_y = 0.0;
        } else {
            self.zoom = zoom.clamp(MIN_ZOOM, MAX_ZOOM);
        }
    }

    pub fn zoom_by(&mut self, factor: f32) {
        let cur = self.effective_zoom();
        self.zoom = (cur * factor).clamp(MIN_ZOOM, MAX_ZOOM);
    }

    pub fn render(&mut self, frame: &mut Frame<'_>, area: Rect, palette: &Palette) {
        self.last_area = area;
        frame.rect(area, palette.background);

        let Some(pic) = self.picture.clone() else {
            if let Some(ref err) = self.error {
                frame.text(
                    FontKind::Ui,
                    13.0,
                    area.x + 24.0,
                    area.y + 40.0,
                    err,
                    palette.error,
                    area,
                );
            }
            return;
        };

        let zoom = self.effective_zoom();
        let density = pic.density.max(1) as f32;
        let draw_w = ((pic.width as f32 / density) * zoom).max(1.0);
        let draw_h = ((pic.height as f32 / density) * zoom).max(1.0);
        let draw_x = area.x + (area.w - draw_w) * 0.5 + self.pan_x;
        let draw_y = area.y + (area.h - draw_h) * 0.5 + self.pan_y;
        let dest = Rect::new(draw_x, draw_y, draw_w, draw_h);

        let scale = frame.scale();
        let max_px = 4096u32;
        let req_w = ((draw_w * scale).round().max(1.0) as u32).min(max_px);
        let req_h = ((draw_h * scale).round().max(1.0) as u32).min(max_px);

        let px = if let Some(cached) = &self.cached_pixels
            && cached.width == req_w
            && cached.height == req_h
        {
            cached.clone()
        } else {
            let rendered = Arc::new(pic.render(req_w, req_h));
            self.cached_pixels = Some(rendered.clone());
            rendered
        };

        frame.within(area, |frame| {
            if pic.transparent {
                frame.checker(dest, 10.0, (palette.checker_a, palette.checker_b), area);
            }
            frame.pixels_scaled(dest, px.width, px.height, &px.rgba, area);
            // Crisp 1px frame around image bounds.
            let border = palette.border;
            frame.rect(Rect::new(dest.x, dest.y, dest.w, 1.0).intersect(area), border);
            frame.rect(
                Rect::new(dest.x, dest.bottom() - 1.0, dest.w, 1.0).intersect(area),
                border,
            );
            frame.rect(Rect::new(dest.x, dest.y, 1.0, dest.h).intersect(area), border);
            frame.rect(
                Rect::new(dest.right() - 1.0, dest.y, 1.0, dest.h).intersect(area),
                border,
            );
        });
    }

    pub fn mouse_down(&mut self, x: f32, y: f32, click_count: u32) {
        if click_count >= 2 {
            // Double click toggles between Fit and 100%.
            if self.zoom <= 0.0 {
                self.zoom = 1.0;
            } else {
                self.zoom = 0.0;
                self.pan_x = 0.0;
                self.pan_y = 0.0;
            }
            return;
        }
        self.dragging = Some((x, y, self.pan_x, self.pan_y));
    }

    pub fn mouse_drag(&mut self, x: f32, y: f32) {
        if let Some((sx, sy, px, py)) = self.dragging {
            self.pan_x = px + (x - sx);
            self.pan_y = py + (y - sy);
        }
    }

    pub fn mouse_up(&mut self) {
        self.dragging = None;
    }

    pub fn scroll(&mut self, dx: f32, dy: f32, zoom_modifier: bool) {
        if zoom_modifier {
            let factor = if dy < 0.0 { 1.12 } else { 1.0 / 1.12 };
            self.zoom_by(factor);
        } else {
            self.pan_x -= dx;
            self.pan_y -= dy;
        }
    }
}

// ============================================================================
// Table Preview (`winc-preview::table` — CSV, TSV, XLSX)
// ============================================================================

/// Native Winc spreadsheet / delimited table renderer state.
pub struct TablePreview {
    pub is_delimited: bool,
    pub tabs: bool,
    pub table: Table,
    pub active_sheet: usize,
    pub scroll_x: f32,
    pub scroll_y: f32,
    col_widths: Vec<f32>,
    source_revision: u64,
    last_area: Rect,
}

impl TablePreview {
    pub fn from_workbook(path: &Path) -> Result<Self, String> {
        let table = table::load_workbook(path)?;
        let mut s = Self {
            is_delimited: false,
            tabs: false,
            table,
            active_sheet: 0,
            scroll_x: 0.0,
            scroll_y: 0.0,
            col_widths: Vec::new(),
            source_revision: 0,
            last_area: Rect::new(0.0, 0.0, 0.0, 0.0),
        };
        s.compute_column_widths();
        Ok(s)
    }

    pub fn from_delimited_text(text: &str, tabs: bool, revision: u64) -> Self {
        let sheet = table::read_delimited(text, tabs);
        let mut s = Self {
            is_delimited: true,
            tabs,
            table: Table {
                sheets: vec![sheet],
            },
            active_sheet: 0,
            scroll_x: 0.0,
            scroll_y: 0.0,
            col_widths: Vec::new(),
            source_revision: revision,
            last_area: Rect::new(0.0, 0.0, 0.0, 0.0),
        };
        s.compute_column_widths();
        s
    }

    pub fn sync_delimited_source(&mut self, text: &str, revision: u64) {
        if !self.is_delimited || self.source_revision == revision {
            return;
        }
        self.source_revision = revision;
        let sheet = table::read_delimited(text, self.tabs);
        self.table = Table {
            sheets: vec![sheet],
        };
        self.active_sheet = 0;
        self.compute_column_widths();
    }

    pub fn set_active_sheet(&mut self, index: usize) {
        if index < self.table.sheets.len() && index != self.active_sheet {
            self.active_sheet = index;
            self.scroll_x = 0.0;
            self.scroll_y = 0.0;
            self.compute_column_widths();
        }
    }

    pub fn sheet_names(&self) -> Vec<String> {
        self.table
            .sheets
            .iter()
            .enumerate()
            .map(|(i, s)| {
                if s.name.is_empty() {
                    format!("Sheet {}", i + 1)
                } else {
                    s.name.clone()
                }
            })
            .collect()
    }

    fn compute_column_widths(&mut self) {
        self.col_widths.clear();
        let Some(sheet) = self.table.sheets.get(self.active_sheet) else {
            return;
        };
        let cols = sheet.columns;
        let sample_rows = sheet.row_count().min(200);
        self.col_widths = vec![84.0; cols];
        for r in 0..sample_rows {
            for (c, cell) in sheet.row(r).enumerate() {
                if c >= cols {
                    break;
                }
                let est = (cell.chars().count() as f32) * 7.6 + 22.0;
                if est > self.col_widths[c] {
                    self.col_widths[c] = est.min(340.0);
                }
            }
        }
    }

    pub fn render(&mut self, frame: &mut Frame<'_>, area: Rect, font_size: f32, palette: &Palette) {
        self.last_area = area;
        frame.rect(area, palette.background);
        let Some(sheet) = self.table.sheets.get(self.active_sheet) else {
            return;
        };

        let row_h = (font_size * 2.15).clamp(24.0, 34.0);
        let header_h = row_h;
        let gutter_w = 48.0;
        let rows = sheet.row_count();
        let cols = sheet.columns;
        let total_w: f32 = self.col_widths.iter().sum();
        let total_h = (rows as f32) * row_h;

        let max_sx = (total_w - (area.w - gutter_w)).max(0.0);
        let max_sy = (total_h - (area.h - header_h)).max(0.0);
        self.scroll_x = self.scroll_x.clamp(0.0, max_sx);
        self.scroll_y = self.scroll_y.clamp(0.0, max_sy);

        let text_size = font_size.clamp(11.0, 15.0);
        let m = frame.metrics(FontKind::Ui, text_size);
        let baseline_off = (row_h + m.ascent - m.descent) * 0.5;
        let header_bg = palette.text.alpha(if palette.dark { 0.06 } else { 0.045 });
        let alt_row_bg = palette.text.alpha(if palette.dark { 0.025 } else { 0.02 });
        let grid_line = palette.border;

        frame.within(area, |frame| {
            let content_clip = Rect::new(
                area.x + gutter_w,
                area.y + header_h,
                (area.w - gutter_w).max(0.0),
                (area.h - header_h).max(0.0),
            );

            // Visible row range.
            let first_row = (self.scroll_y / row_h).floor().max(0.0) as usize;
            let last_row = (((self.scroll_y + content_clip.h) / row_h).ceil() as usize).min(rows);

            // Paint rows.
            for r in first_row..last_row {
                let y = area.y + header_h + (r as f32) * row_h - self.scroll_y;
                if r % 2 == 1 {
                    frame.rect(Rect::new(area.x, y, area.w, row_h), alt_row_bg);
                }

                // Row number gutter.
                let row_label = format!("{}", r + 1);
                let lw = frame.measure(FontKind::Mono, text_size - 1.0, &row_label);
                frame.text(
                    FontKind::Mono,
                    text_size - 1.0,
                    area.x + gutter_w - lw - 10.0,
                    y + baseline_off,
                    &row_label,
                    palette.gutter_text,
                    Rect::new(area.x, area.y + header_h, gutter_w, content_clip.h),
                );

                // Cells.
                let mut cx = area.x + gutter_w - self.scroll_x;
                for c in 0..cols {
                    let cw = self.col_widths[c];
                    if cx + cw >= content_clip.x && cx <= content_clip.right() {
                        let cell_text = sheet.cell(r, c);
                        if !cell_text.is_empty() {
                            let cell_clip =
                                Rect::new(cx + 8.0, y, (cw - 16.0).max(0.0), row_h)
                                    .intersect(content_clip);
                            if cell_clip.w > 0.0 && cell_clip.h > 0.0 {
                                frame.text(
                                    FontKind::Ui,
                                    text_size,
                                    cx + 8.0,
                                    y + baseline_off,
                                    cell_text,
                                    palette.text,
                                    cell_clip,
                                );
                            }
                        }
                    }
                    cx += cw;
                }

                // Horizontal grid line.
                frame.rect(Rect::new(area.x, y + row_h - 1.0, area.w, 1.0), grid_line);
            }

            // Vertical column lines.
            let mut vx = area.x + gutter_w - self.scroll_x;
            for c in 0..cols {
                let cw = self.col_widths[c];
                if vx + cw >= content_clip.x && vx + cw <= content_clip.right() {
                    frame.rect(Rect::new(vx + cw, area.y, 1.0, area.h), grid_line);
                }
                vx += cw;
            }

            // Sticky column header bar (`A`, `B`, `C`, ...).
            frame.rect(Rect::new(area.x, area.y, area.w, header_h), palette.background);
            frame.rect(Rect::new(area.x, area.y, area.w, header_h), header_bg);
            frame.rect(
                Rect::new(area.x, area.y + header_h - 1.0, area.w, 1.0),
                grid_line,
            );
            frame.rect(Rect::new(area.x + gutter_w - 1.0, area.y, 1.0, area.h), grid_line);

            let header_clip = Rect::new(
                area.x + gutter_w,
                area.y,
                (area.w - gutter_w).max(0.0),
                header_h,
            );
            let mut hx = area.x + gutter_w - self.scroll_x;
            for c in 0..cols {
                let cw = self.col_widths[c];
                if hx + cw >= header_clip.x && hx <= header_clip.right() {
                    let name = table::column_name(c);
                    let nw = frame.measure(FontKind::Ui, text_size - 1.0, &name);
                    frame.text(
                        FontKind::Ui,
                        text_size - 1.0,
                        hx + (cw - nw) * 0.5,
                        area.y + baseline_off,
                        &name,
                        palette.text_muted,
                        Rect::new(hx, area.y, cw, header_h).intersect(header_clip),
                    );
                }
                hx += cw;
            }
        });
    }

    pub fn scroll(&mut self, dx: f32, dy: f32) {
        let total_w: f32 = self.col_widths.iter().sum();
        let gutter_w = 48.0;
        let max_sx = if self.last_area.w > 0.0 {
            (total_w - (self.last_area.w - gutter_w)).max(0.0)
        } else {
            0.0
        };
        self.scroll_x = (self.scroll_x + dx).clamp(0.0, max_sx);
        self.scroll_y = (self.scroll_y + dy).max(0.0);
    }
}

// ============================================================================
// PDF Preview (`winc-preview::pdf` — macOS CoreGraphics)
// ============================================================================

/// Native Winc multi-page PDF renderer state.
pub struct PdfPreview {
    doc: pdf::Document,
    /// `0.0` means fit-to-width; positive values are explicit scale factors.
    pub zoom: f32,
    pub scroll_x: f32,
    pub scroll_y: f32,
    cache: HashMap<(usize, u32, u32), Arc<Pixels>>,
    cache_order: Vec<(usize, u32, u32)>,
    last_area: Rect,
}

impl PdfPreview {
    pub fn open(path: &Path) -> Result<Self, String> {
        let doc = pdf::Document::open(path)?;
        Ok(Self {
            doc,
            zoom: 0.0,
            scroll_x: 0.0,
            scroll_y: 0.0,
            cache: HashMap::new(),
            cache_order: Vec::new(),
            last_area: Rect::new(0.0, 0.0, 0.0, 0.0),
        })
    }

    pub fn page_count(&self) -> usize {
        self.doc.pages().len()
    }

    pub fn effective_zoom(&self) -> f32 {
        if self.zoom > 0.0 {
            return self.zoom;
        }
        let max_pw = self
            .doc
            .pages()
            .iter()
            .map(|p| p.width as f32)
            .fold(612.0f32, f32::max);
        let target_w = (self.last_area.w - 64.0).clamp(240.0, 920.0);
        (target_w / max_pw.max(1.0)).clamp(MIN_ZOOM, 4.0)
    }

    pub fn set_zoom(&mut self, zoom: f32) {
        if zoom <= 0.0 {
            self.zoom = 0.0;
            self.scroll_x = 0.0;
        } else {
            self.zoom = zoom.clamp(MIN_ZOOM, MAX_ZOOM);
        }
    }

    pub fn zoom_by(&mut self, factor: f32) {
        let cur = self.effective_zoom();
        self.zoom = (cur * factor).clamp(MIN_ZOOM, MAX_ZOOM);
    }

    pub fn current_page(&self) -> usize {
        let zoom = self.effective_zoom();
        let gap = 18.0;
        let mut y = 24.0;
        let center_y = self.scroll_y + self.last_area.h * 0.35;
        for (i, p) in self.doc.pages().iter().enumerate() {
            let ph = (p.height as f32) * zoom;
            if center_y <= y + ph + gap {
                return i + 1;
            }
            y += ph + gap;
        }
        self.doc.pages().len()
    }

    pub fn render(&mut self, frame: &mut Frame<'_>, area: Rect, palette: &Palette) {
        self.last_area = area;
        frame.rect(area, palette.background);

        let zoom = self.effective_zoom();
        let gap = 18.0;
        let scale = frame.scale();

        let mut total_h = 24.0f32;
        let mut max_w = 0.0f32;
        let mut page_rects: Vec<(f32, f32, f32)> = Vec::with_capacity(self.doc.pages().len());
        for p in self.doc.pages() {
            let pw = (p.width as f32) * zoom;
            let ph = (p.height as f32) * zoom;
            page_rects.push((total_h, pw, ph));
            total_h += ph + gap;
            if pw > max_w {
                max_w = pw;
            }
        }
        total_h += 24.0;

        let max_sy = (total_h - area.h).max(0.0);
        let max_sx = (max_w + 48.0 - area.w).max(0.0);
        self.scroll_y = self.scroll_y.clamp(0.0, max_sy);
        self.scroll_x = self.scroll_x.clamp(0.0, max_sx);

        let view_top = self.scroll_y;
        let view_bottom = self.scroll_y + area.h;

        frame.within(area, |frame| {
            for (idx, &(top, pw, ph)) in page_rects.iter().enumerate() {
                if top + ph < view_top - 40.0 || top > view_bottom + 40.0 {
                    continue;
                }
                let x = if pw + 48.0 <= area.w {
                    area.x + (area.w - pw) * 0.5
                } else {
                    area.x + 24.0 - self.scroll_x
                };
                let y = area.y + top - self.scroll_y;
                let dest = Rect::new(x, y, pw, ph);

                let req_w = ((pw * scale).round().max(1.0) as u32).min(4096);
                let req_h = ((ph * scale).round().max(1.0) as u32).min(4096);
                let key = (idx, req_w, req_h);

                let px = if let Some(cached) = self.cache.get(&key) {
                    Some(cached.clone())
                } else if let Ok(rendered) = self.doc.render(idx, req_w, req_h) {
                    let arc = Arc::new(rendered);
                    if self.cache_order.len() >= 12 {
                        let evict = self.cache_order.remove(0);
                        self.cache.remove(&evict);
                    }
                    self.cache_order.push(key);
                    self.cache.insert(key, arc.clone());
                    Some(arc)
                } else {
                    None
                };

                if let Some(px) = px {
                    frame.pixels_scaled(dest, px.width, px.height, &px.rgba, area);
                } else {
                    frame.rect(dest.intersect(area), Color::hex(0xFFFFFF));
                }

                // Subtle page border.
                let b = palette.border;
                frame.rect(Rect::new(dest.x, dest.y, dest.w, 1.0).intersect(area), b);
                frame.rect(
                    Rect::new(dest.x, dest.bottom() - 1.0, dest.w, 1.0).intersect(area),
                    b,
                );
                frame.rect(Rect::new(dest.x, dest.y, 1.0, dest.h).intersect(area), b);
                frame.rect(
                    Rect::new(dest.right() - 1.0, dest.y, 1.0, dest.h).intersect(area),
                    b,
                );
            }

            // Vertical scrollbar.
            if total_h > area.h + 1.0 {
                let max_scroll = (total_h - area.h).max(1.0);
                let thumb_h = ((area.h / total_h) * area.h).clamp(28.0, area.h - 8.0);
                let thumb_y = area.y + (self.scroll_y / max_scroll) * (area.h - thumb_h);
                frame.rounded(
                    Rect::new(area.right() - SCROLLBAR_W - 2.0, thumb_y, 5.0, thumb_h),
                    palette.scrollbar_thumb,
                    2.5,
                );
            }
        });
    }

    pub fn scroll(&mut self, dx: f32, dy: f32, zoom_modifier: bool) {
        if zoom_modifier {
            let factor = if dy < 0.0 { 1.12 } else { 1.0 / 1.12 };
            self.zoom_by(factor);
        } else {
            let zoom = self.effective_zoom();
            let max_w = self
                .doc
                .pages()
                .iter()
                .map(|p| (p.width as f32) * zoom)
                .fold(0.0f32, f32::max);
            let max_sx = if self.last_area.w > 0.0 {
                (max_w + 48.0 - self.last_area.w).max(0.0)
            } else {
                0.0
            };
            self.scroll_x = (self.scroll_x + dx).clamp(0.0, max_sx);
            self.scroll_y = (self.scroll_y + dy).max(0.0);
        }
    }
}

// ============================================================================
// Helpers
// ============================================================================

pub(crate) fn shift_stroke(stroke: Stroke, dx: f32, dy: f32) -> Stroke {
    match stroke {
        Stroke::Line(x0, y0, x1, y1) => Stroke::Line(x0 + dx, y0 + dy, x1 + dx, y1 + dy),
        Stroke::Circle(cx, cy, r) => Stroke::Circle(cx + dx, cy + dy, r),
        Stroke::Arc(cx, cy, r, a0, a1) => Stroke::Arc(cx + dx, cy + dy, r, a0, a1),
    }
}

pub(crate) fn draw_search_highlight(
    frame: &mut Frame<'_>,
    rect: Rect,
    is_active: bool,
    clip: Rect,
    palette: &Palette,
) {
    let pad_x = if is_active { 1.5 } else { 0.5 };
    let pad_y = if is_active { 1.0 } else { 0.0 };
    let pill = Rect::new(
        rect.x - pad_x,
        rect.y - pad_y,
        (rect.w + pad_x * 2.0).max(4.0),
        (rect.h + pad_y * 2.0).max(4.0),
    );
    let visible = pill.intersect(clip);
    if visible.w <= 0.0 || visible.h <= 0.0 {
        return;
    }
    let fill = if is_active {
        palette.search_current
    } else {
        palette.search_match
    };
    frame.rect_clipped(pill, fill, 3.0, clip);

    if is_active {
        let bw = 1.5f32;
        let border = palette.search_current_border;
        frame.rect(
            Rect::new(pill.x + 1.0, pill.y, (pill.w - 2.0).max(0.0), bw).intersect(clip),
            border,
        );
        frame.rect(
            Rect::new(
                pill.x + 1.0,
                pill.bottom() - bw,
                (pill.w - 2.0).max(0.0),
                bw,
            )
            .intersect(clip),
            border,
        );
        frame.rect(
            Rect::new(pill.x, pill.y + 1.0, bw, (pill.h - 2.0).max(0.0)).intersect(clip),
            border,
        );
        frame.rect(
            Rect::new(
                pill.right() - bw,
                pill.y + 1.0,
                bw,
                (pill.h - 2.0).max(0.0),
            )
            .intersect(clip),
            border,
        );
    }
}

pub(crate) fn measure_prefix(
    frame: &mut Frame<'_>,
    font: FontKind,
    faux: Faux,
    size: f32,
    text: &str,
    char_count: usize,
) -> f32 {
    if char_count == 0 {
        return 0.0;
    }
    let end = text
        .char_indices()
        .nth(char_count)
        .map_or(text.len(), |(i, _)| i);
    frame.measure_faux(font, faux, size, &text[..end])
}

pub(crate) fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
        {
            out.push((hi << 4) | lo);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|_| input.to_owned())
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Strips common Markdown inline formatting markers so rendered preview text
/// can be matched back to its source line inside a parsed block.
fn strip_inline_md_markers(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let chars: Vec<char> = input.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        let ch = chars[i];
        // Handle `[label](url)` -> `label`
        if ch == '[' {
            if let Some(close_bracket) = chars[i + 1..].iter().position(|&c| c == ']') {
                let cb = i + 1 + close_bracket;
                if cb + 1 < chars.len() && chars[cb + 1] == '(' {
                    if let Some(close_paren) = chars[cb + 2..].iter().position(|&c| c == ')') {
                        for &c in &chars[i + 1..cb] {
                            if !matches!(c, '`' | '*' | '~') {
                                out.push(c);
                            }
                        }
                        i = cb + 2 + close_paren + 1;
                        continue;
                    }
                }
            }
        }
        if !matches!(ch, '`' | '*' | '~') {
            out.push(ch);
        }
        i += 1;
    }
    out
}
