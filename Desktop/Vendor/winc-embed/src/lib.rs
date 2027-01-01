//! Embedded Winc editor & diff engine exposed via a minimal C ABI for Adeck macOS.
//!
//! This crate depends directly on unmodified upstream Winc crates (`Desktop/Vendor/winc/crates/*`)
//! so upstream updates can be synced cleanly without maintaining invasive patches.

mod conversation;
mod input;
mod markdown_layout;
mod merge;
mod palette;
mod preview;
mod render;

use std::cell::RefCell;
use std::ffi::{CStr, CString, c_char};
use std::ops::Range;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{Duration, SystemTime};

use ropey::Rope;
use winc_core::{LineEnding, Lines, Selection};
use winc_editor::diff_view::{DiffSide, DiffView, RIGHT};
use winc_editor::format::{Formatter, Job, Plan};
use winc_editor::git::{Blame, BlameCommit, Git};
use winc_editor::shell::Cancel;
use winc_editor::symbols::SymbolKind;
use winc_editor::{DiskChange, Document, DocumentId, LARGE_FILE, Search, encoding, looks_binary, symbols};
use winc_render::{FontKind, Rect, Renderer, SharedGlyphs};
use winc_syntax;

thread_local! {
    /// Process/main-thread shared Winc glyph atlas reused across every `WincEmbed`
    /// instance (editor, diff, merge, inline Markdown, and unified conversation).
    static SHARED_GLYPHS: RefCell<Option<SharedGlyphs>> = const { RefCell::new(None) };
}

use crate::palette::Palette;
pub use crate::preview::{WincActionKind, WincCursorKind, WincPreviewKind, WincPreviewMode};
use crate::preview::{
    MarkdownPreview, PdfPreview, PendingAction, PicturePreview, PreviewState, TablePreview,
    detect_preview_kind, is_latex,
};
use crate::render::{LayoutMetrics, render_embed};

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WincViewMode {
    Empty = 0,
    File = 1,
    DiffSideBySide = 2,
    DiffInline = 3,
    MergeThreeWay = 4,
    Conversation = 5,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WincMergeAction {
    PrevConflict = 1,
    NextConflict = 2,
    AcceptLeftFocused = 3,
    AcceptRightFocused = 4,
    AcceptBothFocused = 5,
    ApplyNonConflicting = 6,
    ResolveAllLeft = 7,
    ResolveAllRight = 8,
    ResetAutoApply = 9,
    ResetToBase = 10,
    Undo = 11,
    Redo = 12,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct WincMergeStatus {
    pub is_active: bool,
    pub total_conflicts: u64,
    pub unresolved_conflicts: u64,
    pub unapplied_non_conflicting: u64,
    pub focused_conflict_unresolved: bool,
    pub can_undo: bool,
    pub can_redo: bool,
    pub has_unsaved_changes: bool,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WincCommand {
    MoveLeft = 1,
    MoveRight = 2,
    MoveUp = 3,
    MoveDown = 4,
    LineStart = 5,
    LineEnd = 6,
    DocStart = 7,
    DocEnd = 8,
    PageUp = 9,
    PageDown = 10,
    SelectAll = 11,
    Newline = 12,
    Backspace = 13,
    Delete = 14,
    DeleteToLineStart = 15,
    DeleteToLineEnd = 16,
    Indent = 17,
    Outdent = 18,
    Undo = 19,
    Redo = 20,
    ToggleComment = 21,
    DeleteLine = 22,
    MoveLineUp = 23,
    MoveLineDown = 24,
    CopyLineUp = 25,
    CopyLineDown = 26,
    JoinLines = 27,
    TrimTrailingWhitespace = 28,
    CaseUpper = 29,
    CaseLower = 30,
    JumpToBracket = 31,
    ExpandSelection = 32,
    ShrinkSelection = 33,
    AddNextOccurrence = 34,
    SelectAllOccurrences = 35,
    AddCursorAbove = 36,
    AddCursorBelow = 37,
    CollapseCursors = 38,
    Fold = 39,
    Unfold = 40,
    ToggleFold = 41,
    FoldAll = 42,
    UnfoldAll = 43,
    FormatJsonPretty = 44,
    FormatJsonCompact = 45,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WincDiffLayout {
    SideBySide = 0,
    Inline = 1,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WincDiskSyncResult {
    Unchanged = 0,
    Reloaded = 1,
    Conflict = 2,
    Deleted = 3,
    Error = 4,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct WincStatus {
    pub mode: WincViewMode,
    pub is_large_file: bool,
    pub is_dirty: bool,
    pub is_read_only: bool,
    pub can_save: bool,
    pub in_conflict: bool,
    pub deleted_on_disk: bool,
    pub has_selection: bool,
    pub has_preedit: bool,
    pub diff_is_identical: bool,
    pub fell_back_from_diff_too_large: bool,
    pub line_count: u64,
    pub cursor_line: u64,
    pub cursor_col: u64,
    pub additions: u64,
    pub deletions: u64,
    pub hunk_count: u64,
    pub current_hunk_index: i64,
    pub search_matches: u64,
    pub search_current: i64,
    pub search_truncated: bool,
    pub search_has_error: bool,
    pub preview_kind: WincPreviewKind,
    pub preview_mode: WincPreviewMode,
    pub can_preview: bool,
    pub can_edit_source: bool,
    pub cursor_kind: WincCursorKind,
    pub preview_zoom: f32,
    pub media_width: u32,
    pub media_height: u32,
    pub page_count: u32,
    pub current_page: u32,
    pub sheet_count: u32,
    pub active_sheet: u32,
    pub cursor_count: u32,
    pub word_wrap: bool,
    pub sticky_scroll: bool,
    pub minimap: bool,
    pub has_folds: bool,
    pub blame_gutter_visible: bool,
    pub inline_blame_visible: bool,
    pub has_blame_data: bool,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct WincRect {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiffLayout {
    SideBySide,
    Inline,
}

impl From<WincDiffLayout> for DiffLayout {
    fn from(value: WincDiffLayout) -> Self {
        match value {
            WincDiffLayout::SideBySide => DiffLayout::SideBySide,
            WincDiffLayout::Inline => DiffLayout::Inline,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) enum DragState {
    None,
    Scrollbar {
        grab_offset: f32,
    },
    Text {
        side: usize,
        anchor: usize,
        click_count: u32,
    },
    SplitDivider,
    Preview,
    Minimap,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct PreviewDiskStamp {
    pub modified: Option<SystemTime>,
    pub len: u64,
}

impl PreviewDiskStamp {
    fn from_path(path: &Path) -> Option<Self> {
        let meta = std::fs::metadata(path).ok()?;
        Some(Self {
            modified: meta.modified().ok(),
            len: meta.len(),
        })
    }
}

pub(crate) enum ContentMode {
    Empty,
    PreviewOnly {
        preview: PreviewState,
        path: PathBuf,
        disk_stamp: Option<PreviewDiskStamp>,
    },
    File {
        doc: Document,
        fell_back_from_diff_too_large: bool,
        preview: Option<PreviewState>,
        preview_mode: WincPreviewMode,
        split_ratio: f32,
    },
    Diff {
        view: Box<DiffView>,
        right_doc: Option<Document>,
        layout: DiffLayout,
        active_side: usize,
        read_selection: Option<(usize, Selection)>,
        scroll_line: f64,
        scroll_x: f32,
    },
    Merge(Box<merge::ThreeWayMergeView>),
    Conversation(Box<conversation::ConversationView>),
}

/// Embedded Winc editor + diff + native preview instance owned by a native macOS `NSView`.
pub struct WincEmbed {
    pub(crate) renderer: Renderer,
    pub(crate) palette: Palette,
    pub(crate) custom_theme_bg_rgb: Option<u32>,
    pub(crate) width: f32,
    pub(crate) height: f32,
    pub(crate) scale: f32,
    pub(crate) font_size: f32,
    pub(crate) tab_width: usize,
    pub(crate) focused: bool,
    pub(crate) caret_visible: bool,
    pub(crate) preedit: String,
    pub(crate) last_metrics: LayoutMetrics,
    pub(crate) caret_rect: Option<Rect>,
    pub(crate) drag: DragState,
    pub(crate) mouse_pos: Option<(f32, f32)>,
    pub(crate) cursor_kind: WincCursorKind,
    pub(crate) pending_actions: Vec<PendingAction>,
    pub(crate) content: ContentMode,
    pub(crate) search: Search,
    pub(crate) markdown_active_search_match: Option<usize>,
    pub(crate) highlighted_lines: Option<(usize, usize)>,
    pub(crate) highlighted_revision: u64,
    pub(crate) deleted_on_disk: bool,
    pub(crate) word_wrap: bool,
    pub(crate) sticky_scroll: bool,
    pub(crate) minimap: bool,
    pub(crate) blame_gutter_visible: bool,
    pub(crate) inline_blame_visible: bool,
    pub(crate) blame: Option<Blame>,
    pub(crate) hovered_blame_commit: Option<u32>,
    pub(crate) cmd_modifier: bool,
    pub(crate) hovered_link: Option<(usize, Range<usize>, String)>,
    pub(crate) next_doc_id: u64,
    pub(crate) last_error: Option<String>,
}

impl WincEmbed {
    pub fn new(width: f32, height: f32, scale: f32, dark: bool, font_size: f32) -> Result<Self, String> {
        let w = width.max(1.0);
        let h = height.max(1.0);
        let s = scale.clamp(1.0, 4.0);
        let fs = font_size.clamp(9.0, 28.0);
        let palette = Palette::for_theme(dark);
        let mut renderer = Renderer::offscreen(w, h, s, palette.background, None, None)?;
        SHARED_GLYPHS.with(|cell| {
            let mut slot = cell.borrow_mut();
            if let Some(shared) = slot.as_ref() {
                renderer.use_glyphs(shared.clone());
            } else {
                *slot = Some(renderer.shared_glyphs());
            }
        });
        let metrics = renderer.metrics(FontKind::Mono, fs);
        let last_metrics = LayoutMetrics::compute(w, h, fs, metrics);

        Ok(Self {
            renderer,
            palette,
            custom_theme_bg_rgb: None,
            width: w,
            height: h,
            scale: s,
            font_size: fs,
            tab_width: 4,
            focused: false,
            caret_visible: true,
            preedit: String::new(),
            last_metrics,
            caret_rect: None,
            drag: DragState::None,
            mouse_pos: None,
            cursor_kind: WincCursorKind::Arrow,
            pending_actions: Vec::new(),
            content: ContentMode::Empty,
            search: Search::default(),
            markdown_active_search_match: None,
            highlighted_lines: None,
            highlighted_revision: 0,
            deleted_on_disk: false,
            word_wrap: false,
            sticky_scroll: true,
            minimap: false,
            blame_gutter_visible: false,
            inline_blame_visible: false,
            blame: None,
            hovered_blame_commit: None,
            cmd_modifier: false,
            hovered_link: None,
            next_doc_id: 1,
            last_error: None,
        })
    }

    fn alloc_id(&mut self) -> DocumentId {
        let id = DocumentId(self.next_doc_id);
        self.next_doc_id += 1;
        id
    }

    pub fn resize(&mut self, width: f32, height: f32, scale: f32) {
        let w = width.max(1.0);
        let h = height.max(1.0);
        let s = scale.clamp(1.0, 4.0);
        let pw = (w * s) as u32;
        let ph = (h * s) as u32;
        let same_pixels = self
            .renderer
            .image()
            .is_some_and(|img| img.width == pw && img.height == ph)
            && (self.scale - s).abs() < 0.001;
        self.width = w;
        self.height = h;
        self.scale = s;
        if same_pixels {
            return;
        }
        let glyphs = self.renderer.shared_glyphs();
        if let Ok(mut next) = Renderer::offscreen(w, h, s, self.palette.background, None, None) {
            next.use_glyphs(glyphs);
            self.renderer = next;
        }
        let metrics = self.renderer.metrics(FontKind::Mono, self.font_size);
        self.last_metrics = LayoutMetrics::compute(w, h, self.font_size, metrics);
        self.sync_word_wrap();
        self.clamp_horizontal_scroll();
    }

    pub fn set_theme(&mut self, dark: bool) {
        if self.palette.dark == dark {
            return;
        }
        self.palette = Palette::for_theme_with_bg(dark, self.custom_theme_bg_rgb);
        self.renderer.set_background(self.palette.background);
        if let Some(md) = self.active_markdown_mut() {
            md.invalidate_layout();
        }
    }

    pub fn set_theme_background(&mut self, custom_bg_rgb: Option<u32>) {
        if self.custom_theme_bg_rgb == custom_bg_rgb {
            return;
        }
        self.custom_theme_bg_rgb = custom_bg_rgb;
        self.palette = Palette::for_theme_with_bg(self.palette.dark, self.custom_theme_bg_rgb);
        self.renderer.set_background(self.palette.background);
        if let Some(md) = self.active_markdown_mut() {
            md.invalidate_layout();
        }
    }

    pub fn open_markdown_text(
        &mut self,
        markdown: &str,
        base_dir: Option<PathBuf>,
        inline_mode: bool,
        custom_bg_rgb: Option<u32>,
    ) -> bool {
        self.last_error = None;
        self.preedit.clear();
        self.drag = DragState::None;
        self.pending_actions.clear();
        self.markdown_active_search_match = None;
        self.highlighted_lines = None;

        let mut md = MarkdownPreview::new(
            markdown,
            0,
            base_dir.clone(),
            false,
            false,
            true,
            Vec::new(),
        );
        md.set_inline_mode(inline_mode, custom_bg_rgb);
        let synthetic_path = base_dir
            .unwrap_or_else(|| PathBuf::from("."))
            .join("response.md");
        self.deleted_on_disk = false;
        self.content = ContentMode::PreviewOnly {
            preview: PreviewState::Markdown(Box::new(md)),
            path: synthetic_path,
            disk_stamp: None,
        };
        true
    }

    pub fn open_conversation(&mut self, wire_bytes: &[u8]) -> bool {
        let Some(doc) = conversation::decode_document(wire_bytes) else {
            self.last_error = Some("invalid conversation wire payload".to_owned());
            return false;
        };
        self.last_error = None;
        self.preedit.clear();
        self.drag = DragState::None;
        self.pending_actions.clear();
        self.markdown_active_search_match = None;
        self.highlighted_lines = None;
        self.content = ContentMode::Conversation(Box::new(conversation::ConversationView::new(doc)));
        true
    }

    pub fn update_conversation(&mut self, wire_bytes: &[u8]) -> bool {
        let Some(doc) = conversation::decode_document(wire_bytes) else {
            self.last_error = Some("invalid conversation wire payload".to_owned());
            return false;
        };
        self.last_error = None;
        if let ContentMode::Conversation(conv) = &mut self.content {
            conv.update_document(doc);
            true
        } else {
            self.preedit.clear();
            self.drag = DragState::None;
            self.pending_actions.clear();
            self.markdown_active_search_match = None;
            self.highlighted_lines = None;
            self.content =
                ContentMode::Conversation(Box::new(conversation::ConversationView::new(doc)));
            true
        }
    }

    pub fn active_conversation(&self) -> Option<&conversation::ConversationView> {
        match &self.content {
            ContentMode::Conversation(conv) => Some(conv),
            _ => None,
        }
    }

    pub fn active_conversation_mut(&mut self) -> Option<&mut conversation::ConversationView> {
        match &mut self.content {
            ContentMode::Conversation(conv) => Some(conv),
            _ => None,
        }
    }

    pub fn conversation_measure_height(&mut self, width: f32) -> f32 {
        let palette = self.palette;
        let font_size = self.font_size;
        let content = &mut self.content;
        let mut measured = 1.0f32;
        let _ = self.renderer.draw(|frame| {
            if let ContentMode::Conversation(conv) = content {
                measured = conv.measure_total_height(frame, width, font_size, &palette);
            }
        });
        measured
    }

    pub fn conversation_set_scroll_y(&mut self, scroll_y: f32) {
        if let Some(conv) = self.active_conversation_mut() {
            conv.set_scroll_y(scroll_y);
        }
    }

    pub fn conversation_set_spinner_phase(&mut self, phase: f32) {
        if let Some(conv) = self.active_conversation_mut() {
            conv.set_spinner_phase(phase);
        }
    }

    pub fn conversation_has_spinner(&self) -> bool {
        self.active_conversation()
            .is_some_and(|conv| conv.has_active_spinner())
    }

    pub fn conversation_hscroll(&mut self, dx: f32, mouse_x: f32, mouse_y: f32) -> bool {
        self.active_conversation_mut()
            .is_some_and(|conv| conv.hscroll_only(dx, Some((mouse_x, mouse_y))))
    }

    pub fn conversation_hit_context(&self, x: f32, y: f32) -> Option<String> {
        self.active_conversation()
            .and_then(|conv| conv.hit_context(x, y))
    }

    pub fn conversation_hovered_code(&self) -> Option<String> {
        self.active_conversation()
            .and_then(|conv| conv.hovered_code_text())
    }

    pub fn conversation_search_match_count(&mut self) -> u64 {
        let spec = self.markdown_search_spec();
        self.active_conversation_mut()
            .map_or(0, |conv| conv.search_match_count(&spec) as u64)
    }

    pub fn conversation_search_match_rect(&mut self, index: u64) -> Option<Rect> {
        let spec = self.markdown_search_spec();
        self.active_conversation_mut()
            .and_then(|conv| conv.search_match_rect(&spec, index as usize))
    }

    pub fn conversation_active_turn_index(&self, probe_y: f32) -> i64 {
        self.active_conversation()
            .map(|conv| conv.active_turn_index(probe_y))
            .unwrap_or(-1)
    }

    pub fn conversation_turn_top_y(&self, turn_id: &str) -> f32 {
        self.active_conversation()
            .map(|conv| conv.turn_top_y(turn_id))
            .unwrap_or(-1.0)
    }

    pub fn conversation_turn_prompt_rect(&self, turn_id: &str) -> Option<Rect> {
        self.active_conversation()
            .and_then(|conv| conv.turn_prompt_rect(turn_id))
    }

    fn active_markdown_mut(&mut self) -> Option<&mut MarkdownPreview> {
        match &mut self.content {
            ContentMode::PreviewOnly {
                preview: PreviewState::Markdown(md),
                ..
            } => Some(md),
            ContentMode::File {
                preview: Some(PreviewState::Markdown(md)),
                ..
            } => Some(md),
            _ => None,
        }
    }

    pub fn set_markdown_background(&mut self, custom_bg_rgb: Option<u32>) {
        if let Some(md) = self.active_markdown_mut() {
            md.set_custom_bg(custom_bg_rgb);
        }
    }

    pub fn markdown_content_height(&mut self, width: f32) -> f32 {
        let safe_width = if width.is_finite() {
            width.clamp(120.0, 4096.0)
        } else {
            560.0
        };
        let palette = self.palette;
        let font_size = self.font_size;
        let content = &mut self.content;
        let mut measured = 0.0f32;
        let _ = self.renderer.draw(|frame| {
            let md = match content {
                ContentMode::PreviewOnly {
                    preview: PreviewState::Markdown(md),
                    ..
                } => Some(md),
                ContentMode::File {
                    preview: Some(PreviewState::Markdown(md)),
                    ..
                } => Some(md),
                _ => None,
            };
            if let Some(md) = md {
                measured = md.measure_height(frame, safe_width, font_size, &palette);
            }
        });
        measured
    }

    pub fn set_markdown_scroll_y(&mut self, scroll_y: f32) {
        if let Some(md) = self.active_markdown_mut() {
            md.set_scroll_y(scroll_y);
        }
    }

    pub fn markdown_hscroll(&mut self, dx: f32, x: f32, y: f32) -> bool {
        self.mouse_pos = Some((x, y));
        if let Some(md) = self.active_markdown_mut() {
            return md.hscroll_only(dx, Some((x, y)));
        }
        false
    }

    pub fn open_file(&mut self, path: &Path, fell_back_from_diff: bool) -> bool {
        self.open_file_with_mode(path, fell_back_from_diff, None)
    }

    pub fn open_image_bytes(&mut self, bytes: &[u8], display_name: &str) -> bool {
        self.last_error = None;
        self.content = ContentMode::Empty;
        self.preedit.clear();
        self.drag = DragState::None;
        self.pending_actions.clear();
        self.highlighted_lines = None;

        let path = PathBuf::from(display_name);
        if winc_preview::image::is_svg(&path) {
            let text = String::from_utf8_lossy(bytes);
            let pic = PicturePreview::from_svg_text(&text, path.parent().map(Path::to_path_buf), 0);
            if let Some(err) = pic.error {
                self.last_error = Some(err);
                return false;
            }
            self.deleted_on_disk = false;
            self.content = ContentMode::PreviewOnly {
                preview: PreviewState::Picture(Box::new(pic)),
                path,
                disk_stamp: None,
            };
            return true;
        }

        match PicturePreview::from_image_bytes(bytes) {
            Ok(pic) => {
                self.deleted_on_disk = false;
                self.content = ContentMode::PreviewOnly {
                    preview: PreviewState::Picture(Box::new(pic)),
                    path,
                    disk_stamp: None,
                };
                true
            }
            Err(err) => {
                self.last_error = Some(err);
                false
            }
        }
    }

    pub fn open_image_rgba(
        &mut self,
        rgba: &[u8],
        width: u32,
        height: u32,
        transparent: bool,
        density: u32,
        file_size: u64,
        display_name: &str,
    ) -> bool {
        self.last_error = None;
        self.content = ContentMode::Empty;
        self.preedit.clear();
        self.drag = DragState::None;
        self.pending_actions.clear();
        self.highlighted_lines = None;

        match PicturePreview::from_rgba(
            width,
            height,
            rgba.to_vec(),
            transparent,
            density,
            file_size,
        ) {
            Ok(pic) => {
                self.deleted_on_disk = false;
                self.content = ContentMode::PreviewOnly {
                    preview: PreviewState::Picture(Box::new(pic)),
                    path: PathBuf::from(display_name),
                    disk_stamp: None,
                };
                true
            }
            Err(err) => {
                self.last_error = Some(err);
                false
            }
        }
    }

    pub fn open_file_with_mode(
        &mut self,
        path: &Path,
        fell_back_from_diff: bool,
        preferred_mode: Option<WincPreviewMode>,
    ) -> bool {
        self.last_error = None;
        self.content = ContentMode::Empty;
        self.preedit.clear();
        self.drag = DragState::None;
        self.pending_actions.clear();
        self.highlighted_lines = None;
        self.deleted_on_disk = false;

        let detected = if fell_back_from_diff {
            WincPreviewKind::None
        } else {
            detect_preview_kind(path)
        };
        let stamp = PreviewDiskStamp::from_path(path);

        // Binary / non-text formats rendered directly by Winc's native preview engine.
        match detected {
            WincPreviewKind::Image => match PicturePreview::from_image_path(path) {
                Ok(pic) => {
                    self.content = ContentMode::PreviewOnly {
                        preview: PreviewState::Picture(Box::new(pic)),
                        path: path.to_path_buf(),
                        disk_stamp: stamp,
                    };
                    return true;
                }
                Err(err) => {
                    self.last_error = Some(err);
                    return false;
                }
            },
            WincPreviewKind::Pdf => match PdfPreview::open(path) {
                Ok(pdf_prev) => {
                    self.content = ContentMode::PreviewOnly {
                        preview: PreviewState::Pdf(Box::new(pdf_prev)),
                        path: path.to_path_buf(),
                        disk_stamp: stamp,
                    };
                    return true;
                }
                Err(err) => {
                    self.last_error = Some(err);
                    return false;
                }
            },
            WincPreviewKind::Table if winc_preview::table::is_workbook(path) => {
                match TablePreview::from_workbook(path) {
                    Ok(tbl) => {
                        self.content = ContentMode::PreviewOnly {
                            preview: PreviewState::Table(Box::new(tbl)),
                            path: path.to_path_buf(),
                            disk_stamp: stamp,
                        };
                        return true;
                    }
                    Err(err) => {
                        self.last_error = Some(err);
                        return false;
                    }
                }
            }
            WincPreviewKind::Document if winc_preview::docx::is_docx(path) => {
                match winc_preview::docx::load(path) {
                    Ok(conv) => {
                        let md = MarkdownPreview::new(
                            &conv.markdown,
                            0,
                            path.parent().map(Path::to_path_buf),
                            false,
                            true,
                            true,
                            conv.media,
                        );
                        self.content = ContentMode::PreviewOnly {
                            preview: PreviewState::Markdown(Box::new(md)),
                            path: path.to_path_buf(),
                            disk_stamp: stamp,
                        };
                        return true;
                    }
                    Err(err) => {
                        self.last_error = Some(err);
                        return false;
                    }
                }
            }
            WincPreviewKind::Document if winc_preview::epub::is_epub(path) => {
                match winc_preview::epub::load(path) {
                    Ok(book) => {
                        let md = MarkdownPreview::new(
                            &book.markdown,
                            0,
                            path.parent().map(Path::to_path_buf),
                            false,
                            true,
                            true,
                            book.media,
                        );
                        self.content = ContentMode::PreviewOnly {
                            preview: PreviewState::Markdown(Box::new(md)),
                            path: path.to_path_buf(),
                            disk_stamp: stamp,
                        };
                        return true;
                    }
                    Err(err) => {
                        self.last_error = Some(err);
                        return false;
                    }
                }
            }
            _ => {}
        }

        // Editable text / source files (optionally paired with live Winc preview).
        let id = self.alloc_id();
        match Document::open(id, path.to_path_buf()) {
            Ok(doc) => {
                let (preview, default_mode) = if !doc.is_large() {
                    let text_str = doc.text().rope().map(Rope::to_string).unwrap_or_default();
                    let base_dir = path.parent().map(Path::to_path_buf);
                    match detected {
                        WincPreviewKind::Markdown => {
                            let md = MarkdownPreview::new(
                                &text_str,
                                doc.revision,
                                base_dir,
                                false,
                                false,
                                false,
                                Vec::new(),
                            );
                            (
                                Some(PreviewState::Markdown(Box::new(md))),
                                WincPreviewMode::Preview,
                            )
                        }
                        WincPreviewKind::Document if is_latex(path) => {
                            let md = MarkdownPreview::new(
                                &text_str,
                                doc.revision,
                                base_dir,
                                true,
                                true,
                                false,
                                Vec::new(),
                            );
                            (
                                Some(PreviewState::Markdown(Box::new(md))),
                                WincPreviewMode::Split,
                            )
                        }
                        WincPreviewKind::Svg => {
                            let pic = PicturePreview::from_svg_text(
                                &text_str,
                                base_dir,
                                doc.revision,
                            );
                            (
                                Some(PreviewState::Picture(Box::new(pic))),
                                WincPreviewMode::Preview,
                            )
                        }
                        WincPreviewKind::Table if winc_preview::table::is_delimited(path) => {
                            let tabs = path
                                .extension()
                                .and_then(|e| e.to_str())
                                .is_some_and(|e| e.eq_ignore_ascii_case("tsv"));
                            let tbl =
                                TablePreview::from_delimited_text(&text_str, tabs, doc.revision);
                            (
                                Some(PreviewState::Table(Box::new(tbl))),
                                WincPreviewMode::Preview,
                            )
                        }
                        _ => (None, WincPreviewMode::Source),
                    }
                } else {
                    (None, WincPreviewMode::Source)
                };

                let preview_mode = if preview.is_some() {
                    preferred_mode.unwrap_or(default_mode)
                } else {
                    WincPreviewMode::Source
                };

                self.content = ContentMode::File {
                    doc,
                    fell_back_from_diff_too_large: fell_back_from_diff,
                    preview,
                    preview_mode,
                    split_ratio: 0.48,
                };
                self.hovered_link = None;
                self.blame = None;
                self.hovered_blame_commit = None;
                self.sync_word_wrap();
                self.refresh_search_if_active();
                true
            }
            Err(err) => {
                self.last_error = Some(err.to_string());
                false
            }
        }
    }

    pub fn set_preview_mode(&mut self, mode: WincPreviewMode) {
        let prev_mode = match &self.content {
            ContentMode::File { preview_mode, .. } => Some(*preview_mode),
            _ => None,
        };
        let prev_md_anchor = if prev_mode == Some(WincPreviewMode::Preview) {
            self.markdown_active_search_match.and_then(|idx| {
                self.active_markdown_ref()
                    .and_then(|md| md.source_anchor_for_match(idx))
            })
        } else {
            None
        };
        let prev_source_from = if matches!(
            prev_mode,
            Some(WincPreviewMode::Source | WincPreviewMode::Split)
        ) {
            self.search.current_match().map(|(from, _)| from)
        } else {
            None
        };

        if let ContentMode::File {
            preview,
            preview_mode,
            ..
        } = &mut self.content
            && preview.is_some()
        {
            *preview_mode = mode;
        }
        self.sync_word_wrap();
        self.clamp_horizontal_scroll();

        if self.search.query.is_empty() {
            return;
        }

        if self.is_standalone_markdown_preview() {
            self.ensure_markdown_preview_layout();
            if let Some(from) = prev_source_from {
                self.sync_markdown_preview_to_source_match(from);
            }
            let spec = self.markdown_search_spec();
            let count = self
                .active_markdown_mut()
                .map_or(0, |md| md.search_match_count(&spec));
            if count == 0 {
                self.markdown_active_search_match = None;
            } else if self
                .markdown_active_search_match
                .is_none_or(|idx| idx >= count)
            {
                let next = self
                    .active_markdown_mut()
                    .and_then(|md| md.first_search_match_near_viewport(&spec, false));
                self.markdown_active_search_match = next;
                if let Some(idx) = next {
                    let reveal_spec = self.markdown_search_spec();
                    if let Some(md) = self.active_markdown_mut() {
                        md.scroll_to_search_match(&reveal_spec, idx);
                    }
                }
            }
        } else {
            self.refresh_search_if_active();
            if let Some((byte_range, occ)) = prev_md_anchor {
                self.select_source_match_near_bytes(byte_range, occ);
            }
            if self.is_split_markdown() {
                if let Some((from, _)) = self.search.current_match() {
                    self.sync_markdown_preview_to_source_match(from);
                } else {
                    self.markdown_active_search_match = None;
                }
            }
        }
    }

    pub fn set_split_ratio(&mut self, ratio: f32) {
        if let ContentMode::File { split_ratio, .. } = &mut self.content {
            *split_ratio = ratio.clamp(0.2, 0.8);
        }
        self.sync_word_wrap();
        self.clamp_horizontal_scroll();
    }

    pub fn set_zoom(&mut self, zoom: f32) {
        let preview = match &mut self.content {
            ContentMode::PreviewOnly { preview, .. } => Some(preview),
            ContentMode::File {
                preview: Some(prev),
                ..
            } => Some(prev),
            _ => None,
        };
        if let Some(prev) = preview {
            match prev {
                PreviewState::Picture(pic) => pic.set_zoom(zoom),
                PreviewState::Pdf(pdf_prev) => pdf_prev.set_zoom(zoom),
                _ => {}
            }
        }
    }

    pub fn zoom_by(&mut self, factor: f32) {
        let preview = match &mut self.content {
            ContentMode::PreviewOnly { preview, .. } => Some(preview),
            ContentMode::File {
                preview: Some(prev),
                ..
            } => Some(prev),
            _ => None,
        };
        if let Some(prev) = preview {
            match prev {
                PreviewState::Picture(pic) => pic.zoom_by(factor),
                PreviewState::Pdf(pdf_prev) => pdf_prev.zoom_by(factor),
                _ => {}
            }
        }
    }

    pub fn set_active_sheet(&mut self, index: usize) {
        let preview = match &mut self.content {
            ContentMode::PreviewOnly { preview, .. } => Some(preview),
            ContentMode::File {
                preview: Some(prev),
                ..
            } => Some(prev),
            _ => None,
        };
        if let Some(PreviewState::Table(tbl)) = preview {
            tbl.set_active_sheet(index);
        }
    }

    pub fn sheet_name(&self, index: usize) -> Option<String> {
        let preview = match &self.content {
            ContentMode::PreviewOnly { preview, .. } => Some(preview),
            ContentMode::File {
                preview: Some(prev),
                ..
            } => Some(prev),
            _ => None,
        };
        if let Some(PreviewState::Table(tbl)) = preview {
            tbl.sheet_names().get(index).cloned()
        } else {
            None
        }
    }

    pub fn take_action(&mut self) -> Option<PendingAction> {
        if self.pending_actions.is_empty() {
            None
        } else {
            Some(self.pending_actions.remove(0))
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn open_diff(
        &mut self,
        old_bytes: Option<&[u8]>,
        old_missing: bool,
        new_path: Option<&Path>,
        new_bytes: Option<&[u8]>,
        new_missing: bool,
        display_name: &str,
        layout: DiffLayout,
    ) -> bool {
        self.last_error = None;
        self.content = ContentMode::Empty;
        self.preedit.clear();
        self.drag = DragState::None;

        // Protect memory: if working-tree file exceeds LARGE_FILE (16 MiB), fall back
        // cleanly to Winc's disk-backed LargeText editor mode instead of computing a diff.
        if let Some(path) = new_path
            && !new_missing
            && let Ok(meta) = std::fs::metadata(path)
            && meta.len() > LARGE_FILE
        {
            return self.open_file(path, true);
        }

        if let Some(old) = old_bytes
            && old.len() as u64 > LARGE_FILE
        {
            if let Some(path) = new_path
                && !new_missing
                && path.exists()
            {
                return self.open_file(path, true);
            }
            self.last_error = Some("File is too large for diff view.".to_owned());
            return false;
        }

        if let Some(old) = old_bytes
            && looks_binary(old)
        {
            self.last_error = Some("Binary file cannot be displayed as text diff.".to_owned());
            return false;
        }

        // Open editable right-side Document when a working-tree file path exists.
        let right_doc = if let Some(path) = new_path
            && !new_missing
        {
            let id = self.alloc_id();
            match Document::open(id, path.to_path_buf()) {
                Ok(doc) => {
                    if doc.is_large() {
                        self.content = ContentMode::File {
                            doc,
                            fell_back_from_diff_too_large: true,
                            preview: None,
                            preview_mode: WincPreviewMode::Source,
                            split_ratio: 0.48,
                        };
                        self.refresh_search_if_active();
                        return true;
                    }
                    Some(doc)
                }
                Err(err) => {
                    self.last_error = Some(err.to_string());
                    return false;
                }
            }
        } else {
            None
        };

        let language = right_doc
            .as_ref()
            .map(|d| d.highlighter.language())
            .unwrap_or_else(|| winc_syntax::detect(display_name));

        let new_text: String = if let Some(doc) = &right_doc {
            doc.text()
                .rope()
                .map(Rope::to_string)
                .unwrap_or_default()
        } else if let Some(bytes) = new_bytes {
            if looks_binary(bytes) {
                self.last_error = Some("Binary file cannot be displayed as text diff.".to_owned());
                return false;
            }
            String::from_utf8_lossy(bytes).into_owned()
        } else {
            String::new()
        };

        let old_text: String = if let Some(bytes) = old_bytes {
            if let Some(doc) = &right_doc {
                encoding::decode_as(bytes, doc.encoding).0
            } else {
                encoding::decode(bytes).text.into_owned()
            }
        } else {
            String::new()
        };

        let left = DiffSide::new("Original", &old_text, None, language).with_missing(old_missing);
        let right = DiffSide::new(
            "Modified",
            &new_text,
            new_path.map(Path::to_path_buf),
            language,
        )
        .with_missing(new_missing);

        let mut view = DiffView::new(left, right);
        view.set_unified(layout == DiffLayout::Inline);
        view.set_collapse(true, 0);

        let initial_scroll = view
            .hunk_rows[RIGHT]
            .first()
            .map(|r| view.pos_of(RIGHT, r.start.saturating_sub(3) as f64))
            .unwrap_or(0.0);

        self.content = ContentMode::Diff {
            view: Box::new(view),
            right_doc,
            layout,
            active_side: RIGHT,
            read_selection: None,
            scroll_line: initial_scroll,
            scroll_x: 0.0,
        };
        self.refresh_search_if_active();
        true
    }

    #[allow(clippy::too_many_arguments)]
    pub fn open_merge(
        &mut self,
        base_bytes: Option<&[u8]>,
        ours_bytes: Option<&[u8]>,
        theirs_bytes: Option<&[u8]>,
        display_name: &str,
        left_title: &str,
        center_title: &str,
        right_title: &str,
        auto_apply_non_conflicting: bool,
    ) -> bool {
        self.last_error = None;
        self.content = ContentMode::Empty;
        self.preedit.clear();
        self.drag = DragState::None;

        let decode_side = |bytes: Option<&[u8]>| -> String {
            bytes
                .map(|b| encoding::decode(b).text.into_owned())
                .unwrap_or_default()
        };
        let base_text = decode_side(base_bytes);
        let ours_text = decode_side(ours_bytes);
        let theirs_text = decode_side(theirs_bytes);

        let id = self.alloc_id();
        let view = merge::ThreeWayMergeView::new(
            id,
            &base_text,
            &ours_text,
            &theirs_text,
            display_name,
            left_title.to_owned(),
            center_title.to_owned(),
            right_title.to_owned(),
            auto_apply_non_conflicting,
        );
        self.content = ContentMode::Merge(Box::new(view));
        true
    }

    pub fn merge_status(&self) -> WincMergeStatus {
        let ContentMode::Merge(merge) = &self.content else {
            return WincMergeStatus::default();
        };
        WincMergeStatus {
            is_active: true,
            total_conflicts: merge.total_conflicts() as u64,
            unresolved_conflicts: merge.unresolved_conflicts() as u64,
            unapplied_non_conflicting: merge.unapplied_non_conflicting() as u64,
            focused_conflict_unresolved: merge.focused_conflict_unresolved(),
            can_undo: merge.can_undo(),
            can_redo: merge.can_redo(),
            has_unsaved_changes: merge.has_unsaved_changes(),
        }
    }

    pub fn run_merge_action(&mut self, action: WincMergeAction) -> bool {
        let ContentMode::Merge(merge) = &mut self.content else {
            return false;
        };
        match action {
            WincMergeAction::PrevConflict => merge.navigate_conflict(-1),
            WincMergeAction::NextConflict => merge.navigate_conflict(1),
            WincMergeAction::AcceptLeftFocused => merge.accept_left_focused(),
            WincMergeAction::AcceptRightFocused => merge.accept_right_focused(),
            WincMergeAction::AcceptBothFocused => merge.accept_both_focused(),
            WincMergeAction::ApplyNonConflicting => merge.apply_all_non_conflicting() > 0,
            WincMergeAction::ResolveAllLeft => merge.resolve_all_conflicts(true) > 0,
            WincMergeAction::ResolveAllRight => merge.resolve_all_conflicts(false) > 0,
            WincMergeAction::ResetAutoApply => {
                merge.reset(true);
                true
            }
            WincMergeAction::ResetToBase => {
                merge.reset(false);
                true
            }
            WincMergeAction::Undo => merge.undo(),
            WincMergeAction::Redo => merge.redo(),
        }
    }

    pub fn set_diff_layout(&mut self, next: DiffLayout) {
        if let ContentMode::Diff {
            view,
            layout,
            scroll_line,
            ..
        } = &mut self.content
        {
            if *layout == next {
                return;
            }
            let current_row = view.row_at(RIGHT, *scroll_line);
            *layout = next;
            view.set_unified(next == DiffLayout::Inline);
            *scroll_line = view.pos_of(RIGHT, current_row);
        }
        self.clamp_horizontal_scroll();
    }

    pub fn move_hunk(&mut self, delta: i32) -> bool {
        let ContentMode::Diff {
            view, scroll_line, ..
        } = &mut self.content
        else {
            return false;
        };
        if view.hunks.is_empty() {
            return false;
        }
        let current = view.current_hunk(*scroll_line);
        let target = if delta >= 0 {
            match current {
                Some(idx) => (idx + delta as usize).min(view.hunks.len() - 1),
                None => 0,
            }
        } else {
            let back = delta.unsigned_abs() as usize;
            match current {
                Some(idx) => idx.saturating_sub(back),
                None => 0,
            }
        };
        self.jump_to_hunk(target);
        true
    }

    pub fn jump_to_hunk(&mut self, index: usize) {
        let ContentMode::Diff {
            view, scroll_line, ..
        } = &mut self.content
        else {
            return;
        };
        if index >= view.hunks.len() {
            return;
        }
        let pos = view.hunk_pos(index);
        *scroll_line = (pos - 3.0).max(0.0);
        view.focus = Some((index, *scroll_line));
    }

    pub fn save(&mut self) -> bool {
        self.last_error = None;
        let saved = match &mut self.content {
            ContentMode::Empty | ContentMode::PreviewOnly { .. } => false,
            ContentMode::File { doc, .. } => match doc.save() {
                Ok(()) => true,
                Err(err) => {
                    self.last_error = Some(err.to_string());
                    false
                }
            },
            ContentMode::Diff { right_doc, .. } => {
                let Some(doc) = right_doc.as_mut() else {
                    return false;
                };
                match doc.save() {
                    Ok(()) => true,
                    Err(err) => {
                        self.last_error = Some(err.to_string());
                        false
                    }
                }
            }
            ContentMode::Merge(_) | ContentMode::Conversation(_) => false,
        };
        if saved {
            self.deleted_on_disk = false;
        }
        saved
    }

    /// Checks the backing file on disk using upstream `winc_editor::Document::sync_with_disk()`
    /// (and `(mtime, len)` comparison for binary `PreviewOnly` formats).
    ///
    /// - Clean files modified on disk are reloaded in-place while preserving preview mode,
    ///   zoom, active workbook sheet, and search highlights.
    /// - Dirty files modified on disk enter `in_conflict` without overwriting local edits.
    /// - Files deleted or moved away from disk set `deleted_on_disk` without losing buffer state.
    pub fn sync_with_disk(&mut self) -> WincDiskSyncResult {
        self.last_error = None;
        match &mut self.content {
            ContentMode::Empty | ContentMode::Merge(_) | ContentMode::Conversation(_) => {
                WincDiskSyncResult::Unchanged
            }
            ContentMode::File { doc, preview, .. } => {
                if doc.deleted_on_disk() {
                    self.deleted_on_disk = true;
                    return WincDiskSyncResult::Deleted;
                }
                let was_deleted = self.deleted_on_disk;
                self.deleted_on_disk = false;
                match doc.sync_with_disk() {
                    Ok(DiskChange::Unchanged) => {
                        if was_deleted {
                            WincDiskSyncResult::Reloaded
                        } else {
                            WincDiskSyncResult::Unchanged
                        }
                    }
                    Ok(DiskChange::Reloaded | DiskChange::Appended) => {
                        if let Some(prev) = preview.as_mut() {
                            render::sync_preview_with_doc(prev, doc);
                        }
                        self.preedit.clear();
                        self.refresh_search_if_active();
                        WincDiskSyncResult::Reloaded
                    }
                    Ok(DiskChange::Conflict) => WincDiskSyncResult::Conflict,
                    Err(err) => {
                        self.last_error = Some(err.to_string());
                        WincDiskSyncResult::Error
                    }
                }
            }
            ContentMode::Diff {
                view, right_doc, ..
            } => {
                let Some(doc) = right_doc.as_mut() else {
                    return WincDiskSyncResult::Unchanged;
                };
                if doc.deleted_on_disk() {
                    self.deleted_on_disk = true;
                    return WincDiskSyncResult::Deleted;
                }
                let was_deleted = self.deleted_on_disk;
                self.deleted_on_disk = false;
                match doc.sync_with_disk() {
                    Ok(DiskChange::Unchanged) => {
                        if was_deleted {
                            WincDiskSyncResult::Reloaded
                        } else {
                            WincDiskSyncResult::Unchanged
                        }
                    }
                    Ok(DiskChange::Reloaded | DiskChange::Appended) => {
                        if let Some(rope) = doc.text().rope() {
                            view.set_new_text(rope.clone());
                        }
                        self.preedit.clear();
                        self.refresh_search_if_active();
                        WincDiskSyncResult::Reloaded
                    }
                    Ok(DiskChange::Conflict) => WincDiskSyncResult::Conflict,
                    Err(err) => {
                        self.last_error = Some(err.to_string());
                        WincDiskSyncResult::Error
                    }
                }
            }
            ContentMode::PreviewOnly {
                preview,
                path,
                disk_stamp,
            } => {
                let path = path.as_path();
                let Some(prev_stamp) = *disk_stamp else {
                    return WincDiskSyncResult::Unchanged;
                };
                match std::fs::metadata(path) {
                    Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                        self.deleted_on_disk = true;
                        WincDiskSyncResult::Deleted
                    }
                    Err(err) => {
                        self.last_error = Some(err.to_string());
                        WincDiskSyncResult::Error
                    }
                    Ok(meta) => {
                        let next_stamp = PreviewDiskStamp {
                            modified: meta.modified().ok(),
                            len: meta.len(),
                        };
                        let was_deleted = self.deleted_on_disk;
                        self.deleted_on_disk = false;
                        if next_stamp == prev_stamp && !was_deleted {
                            return WincDiskSyncResult::Unchanged;
                        }
                        let reloaded = match preview {
                            PreviewState::Picture(old_pic) => {
                                let saved_zoom = old_pic.zoom;
                                PicturePreview::from_image_path(path).map(|mut pic| {
                                    pic.set_zoom(saved_zoom);
                                    PreviewState::Picture(Box::new(pic))
                                })
                            }
                            PreviewState::Pdf(old_pdf) => {
                                let saved_zoom = old_pdf.zoom;
                                PdfPreview::open(path).map(|mut pdf| {
                                    pdf.set_zoom(saved_zoom);
                                    PreviewState::Pdf(Box::new(pdf))
                                })
                            }
                            PreviewState::Table(old_tbl) => {
                                let saved_sheet = old_tbl.active_sheet;
                                TablePreview::from_workbook(path).map(|mut tbl| {
                                    tbl.set_active_sheet(saved_sheet);
                                    PreviewState::Table(Box::new(tbl))
                                })
                            }
                            PreviewState::Markdown(_) => {
                                if winc_preview::docx::is_docx(path) {
                                    winc_preview::docx::load(path).map(|conv| {
                                        let md = MarkdownPreview::new(
                                            &conv.markdown,
                                            0,
                                            path.parent().map(Path::to_path_buf),
                                            false,
                                            true,
                                            true,
                                            conv.media,
                                        );
                                        PreviewState::Markdown(Box::new(md))
                                    })
                                } else if winc_preview::epub::is_epub(path) {
                                    winc_preview::epub::load(path).map(|book| {
                                        let md = MarkdownPreview::new(
                                            &book.markdown,
                                            0,
                                            path.parent().map(Path::to_path_buf),
                                            false,
                                            true,
                                            true,
                                            book.media,
                                        );
                                        PreviewState::Markdown(Box::new(md))
                                    })
                                } else {
                                    return WincDiskSyncResult::Unchanged;
                                }
                            }
                        };
                        match reloaded {
                            Ok(next_preview) => {
                                *preview = next_preview;
                                *disk_stamp = Some(next_stamp);
                                self.refresh_search_if_active();
                                WincDiskSyncResult::Reloaded
                            }
                            Err(err) => {
                                self.last_error = Some(err);
                                WincDiskSyncResult::Error
                            }
                        }
                    }
                }
            }
        }
    }

    /// Returns `true` if saving right now would overwrite external disk changes
    /// (also promotes an undetected external edit into `in_conflict`).
    pub fn check_overwrite(&mut self) -> bool {
        match &mut self.content {
            ContentMode::File { doc, .. } => doc.check_overwrite(),
            ContentMode::Diff {
                right_doc: Some(doc),
                ..
            } => doc.check_overwrite(),
            _ => false,
        }
    }

    /// Resolves a disk conflict by loading the on-disk version (as an undoable `⌘Z` edit
    /// for editable documents) and clearing the conflict state.
    pub fn take_disk_version(&mut self) -> bool {
        self.last_error = None;
        let ok = match &mut self.content {
            ContentMode::File { doc, preview, .. } => match doc.take_disk_version() {
                Ok(_) => {
                    if let Some(prev) = preview.as_mut() {
                        render::sync_preview_with_doc(prev, doc);
                    }
                    true
                }
                Err(err) => {
                    self.last_error = Some(err.to_string());
                    false
                }
            },
            ContentMode::Diff {
                view,
                right_doc: Some(doc),
                ..
            } => match doc.take_disk_version() {
                Ok(_) => {
                    if let Some(rope) = doc.text().rope() {
                        view.set_new_text(rope.clone());
                    }
                    true
                }
                Err(err) => {
                    self.last_error = Some(err.to_string());
                    false
                }
            },
            _ => false,
        };
        if ok {
            self.deleted_on_disk = false;
            self.preedit.clear();
            self.refresh_search_if_active();
        }
        ok
    }

    /// Resolves a disk conflict by keeping local unsaved edits so the next `save()`
    /// will overwrite the disk file.
    pub fn keep_mine(&mut self) {
        match &mut self.content {
            ContentMode::File { doc, .. } => doc.keep_mine(),
            ContentMode::Diff {
                right_doc: Some(doc),
                ..
            } => doc.keep_mine(),
            _ => {}
        }
    }

    /// Reads the current on-disk text of the active document (decoded with the document's
    /// encoding and normalized to `\n`) for side-by-side conflict comparison.
    pub fn copy_disk_text(&self) -> Option<String> {
        let doc = match &self.content {
            ContentMode::File { doc, .. } => doc,
            ContentMode::Diff {
                right_doc: Some(doc),
                ..
            } => doc,
            _ => return None,
        };
        doc.disk_text().ok()
    }

    pub(crate) fn show_blame_gutter(&self) -> bool {
        self.blame_gutter_visible && self.blame.is_some()
    }

    /// Computes the active text pane's column budget (in monospace cells) when word wrap is enabled.
    pub(crate) fn file_wrap_cols(&self) -> Option<usize> {
        if !self.word_wrap {
            return None;
        }
        let ContentMode::File {
            doc,
            preview,
            preview_mode,
            split_ratio,
            ..
        } = &self.content
        else {
            return None;
        };
        if *preview_mode == WincPreviewMode::Preview {
            return None;
        }
        let pane_w = if *preview_mode == WincPreviewMode::Split
            && preview.is_some()
            && self.width >= 360.0
        {
            render::split_divider_x(self.width, *split_ratio)
        } else {
            self.width
        };
        let pane_lm = LayoutMetrics {
            width: pane_w,
            ..self.last_metrics
        };
        let layout = render::file_layout_with_options(
            pane_lm,
            doc.text().line_count().max(1),
            self.minimap,
            self.show_blame_gutter(),
        );
        let usable_px = (layout.text.w - render::TEXT_PAD - render::SCROLLBAR_W - 6.0).max(40.0);
        let cols = (usable_px / self.last_metrics.cell.max(1.0)).floor() as usize;
        Some(cols.max(20))
    }

    /// Synchronizes `Document` soft-wrap breaks with the current viewport width & `word_wrap` flag.
    pub(crate) fn sync_word_wrap(&mut self) {
        let wrap_cols = self.file_wrap_cols();
        let tab_width = self.tab_width;
        let visible_rows = self.last_metrics.visible_rows().ceil().max(1.0) as usize;
        if let ContentMode::File { doc, .. } = &mut self.content {
            doc.ensure_wrap(wrap_cols, tab_width);
            if wrap_cols.is_some() {
                if doc.is_large() {
                    let first = doc.scroll_line.floor().max(0.0) as usize;
                    doc.preview_wrap(first, visible_rows + 8);
                }
                doc.scroll_x = 0.0;
            }
        }
    }

    pub fn set_word_wrap(&mut self, enabled: bool) {
        if self.word_wrap == enabled {
            return;
        }
        self.word_wrap = enabled;
        self.sync_word_wrap();
        self.clamp_horizontal_scroll();
    }

    pub fn set_sticky_scroll(&mut self, enabled: bool) {
        self.sticky_scroll = enabled;
    }

    pub fn set_minimap(&mut self, enabled: bool) {
        if self.minimap == enabled {
            return;
        }
        self.minimap = enabled;
        self.sync_word_wrap();
        self.clamp_horizontal_scroll();
    }

    pub fn set_blame_gutter_visible(&mut self, visible: bool) {
        if self.blame_gutter_visible == visible {
            return;
        }
        self.blame_gutter_visible = visible;
        if !visible {
            self.hovered_blame_commit = None;
            if !self.inline_blame_visible {
                self.blame = None;
            }
        }
        self.sync_word_wrap();
        self.clamp_horizontal_scroll();
    }

    pub fn set_inline_blame_visible(&mut self, visible: bool) {
        if self.inline_blame_visible == visible {
            return;
        }
        self.inline_blame_visible = visible;
        if !visible && !self.blame_gutter_visible {
            self.blame = None;
            self.hovered_blame_commit = None;
        }
    }

    pub fn set_blame_wire(&mut self, wire: Option<&str>) {
        let was_shown = self.show_blame_gutter();
        self.hovered_blame_commit = None;
        self.blame = wire.filter(|s| !s.is_empty()).and_then(decode_blame_wire);
        if self.show_blame_gutter() != was_shown {
            self.sync_word_wrap();
            self.clamp_horizontal_scroll();
        }
    }

    /// Jumps the caret to a 1-based line (and optional 1-based column) in file mode.
    pub fn goto_line(&mut self, line_1based: usize, col_1based: usize) {
        let visible = self.last_metrics.visible_rows();
        let width = self.width;
        if let ContentMode::File {
            doc,
            preview,
            preview_mode,
            ..
        } = &mut self.content
        {
            if *preview_mode == WincPreviewMode::Preview && preview.is_some() {
                *preview_mode = if width >= 360.0 {
                    WincPreviewMode::Split
                } else {
                    WincPreviewMode::Source
                };
            }
            let line_count = doc.text().line_count().max(1);
            let target_line = line_1based.saturating_sub(1).min(line_count - 1);
            if doc.folds().is_hidden(target_line) {
                doc.unfold_at(target_line);
            }
            let line_start = doc.text().line_start(target_line);
            let line_len = doc.text().line_len(target_line);
            let target_col = col_1based.saturating_sub(1).min(line_len);
            let pos = line_start + target_col;
            doc.collapse_selections();
            doc.selection = Selection::point(pos);
            doc.goal_cell = None;

            let total_rows = doc.folds().row_count(line_count) as f64;
            let visual_row = doc.folds().row_of(target_line) as f64;
            let max_scroll = (total_rows - visible).max(0.0);
            doc.scroll_line = (visual_row - visible * 0.35).clamp(0.0, max_scroll);
            if target_col == 0 {
                doc.scroll_x = 0.0;
            }
        }
        self.sync_word_wrap();
        self.ensure_caret_visible();
    }

    /// Replaces the currently active search match with `replacement` and steps to the next match.
    pub fn replace_current(&mut self, replacement: &str) -> bool {
        self.last_error = None;
        self.search.replacement = replacement.to_owned();
        let replaced = match &mut self.content {
            ContentMode::File { doc, preview, .. } => match self.search.replace_current(doc) {
                Ok(true) => {
                    if let Some(prev) = preview.as_mut() {
                        render::sync_preview_with_doc(prev, doc);
                    }
                    true
                }
                Ok(false) => false,
                Err(msg) => {
                    self.last_error = Some(msg.to_owned());
                    false
                }
            },
            ContentMode::Diff {
                view,
                right_doc: Some(doc),
                ..
            } => match self.search.replace_current(doc) {
                Ok(true) => {
                    if let Some(rope) = doc.text().rope() {
                        view.set_new_text(rope.clone());
                    }
                    true
                }
                Ok(false) => false,
                Err(msg) => {
                    self.last_error = Some(msg.to_owned());
                    false
                }
            },
            _ => false,
        };
        if replaced {
            self.sync_word_wrap();
            self.refresh_search_if_active();
            self.ensure_caret_visible();
        }
        replaced
    }

    /// Replaces every search match in the active document with `replacement` in one undoable edit.
    pub fn replace_all(&mut self, replacement: &str) -> usize {
        self.last_error = None;
        self.search.replacement = replacement.to_owned();
        let count = match &mut self.content {
            ContentMode::File { doc, preview, .. } => match self.search.replace_all(doc) {
                Ok(n) => {
                    if n > 0
                        && let Some(prev) = preview.as_mut()
                    {
                        render::sync_preview_with_doc(prev, doc);
                    }
                    n
                }
                Err(msg) => {
                    self.last_error = Some(msg.to_owned());
                    0
                }
            },
            ContentMode::Diff {
                view,
                right_doc: Some(doc),
                ..
            } => match self.search.replace_all(doc) {
                Ok(n) => {
                    if n > 0
                        && let Some(rope) = doc.text().rope()
                    {
                        view.set_new_text(rope.clone());
                    }
                    n
                }
                Err(msg) => {
                    self.last_error = Some(msg.to_owned());
                    0
                }
            },
            _ => 0,
        };
        if count > 0 {
            self.sync_word_wrap();
            self.refresh_search_if_active();
            self.ensure_caret_visible();
        }
        count
    }

    pub fn set_line_ending(&mut self, crlf: bool) -> bool {
        self.last_error = None;
        let ending = if crlf { LineEnding::CrLf } else { LineEnding::Lf };
        let doc = match &mut self.content {
            ContentMode::File { doc, .. } => doc,
            ContentMode::Diff {
                right_doc: Some(doc),
                ..
            } => doc,
            _ => return false,
        };
        match doc.change_line_ending(ending) {
            Ok(()) => true,
            Err(err) => {
                self.last_error = Some(err.to_owned());
                false
            }
        }
    }

    fn resolve_encoding_by_label(label: &str) -> Option<encoding::Encoding> {
        let norm = |s: &str| -> String {
            s.chars()
                .filter(|c| c.is_ascii_alphanumeric())
                .map(|c| c.to_ascii_lowercase())
                .collect()
        };
        let target = norm(label);
        if target.is_empty() {
            return None;
        }
        for (enc, _) in encoding::CHOICES {
            if norm(encoding::label(*enc)) == target {
                return Some(*enc);
            }
        }
        match target.as_str() {
            "utf8" => Some(encoding::Encoding::Utf8),
            "utf8bom" => Some(encoding::Encoding::Utf8Bom),
            "utf16le" => Some(encoding::Encoding::Utf16Le),
            "utf16be" => Some(encoding::Encoding::Utf16Be),
            "latin1" | "iso88591" => encoding::CHOICES
                .iter()
                .find(|(e, _)| norm(encoding::label(*e)) == "windows1252")
                .map(|(e, _)| *e),
            _ => None,
        }
    }

    pub fn reopen_with_encoding(&mut self, label: &str) -> bool {
        self.last_error = None;
        let Some(enc) = Self::resolve_encoding_by_label(label) else {
            self.last_error = Some(format!("Unsupported encoding: {label}"));
            return false;
        };
        let ok = match &mut self.content {
            ContentMode::File { doc, preview, .. } => match doc.reopen_with_encoding(enc) {
                Ok(()) => {
                    if let Some(prev) = preview.as_mut() {
                        render::sync_preview_with_doc(prev, doc);
                    }
                    true
                }
                Err(err) => {
                    self.last_error = Some(err);
                    false
                }
            },
            ContentMode::Diff {
                view,
                right_doc: Some(doc),
                ..
            } => match doc.reopen_with_encoding(enc) {
                Ok(()) => {
                    if let Some(rope) = doc.text().rope() {
                        view.set_new_text(rope.clone());
                    }
                    true
                }
                Err(err) => {
                    self.last_error = Some(err);
                    false
                }
            },
            _ => false,
        };
        if ok {
            self.sync_word_wrap();
            self.refresh_search_if_active();
        }
        ok
    }

    pub fn set_save_encoding(&mut self, label: &str) -> bool {
        self.last_error = None;
        let Some(enc) = Self::resolve_encoding_by_label(label) else {
            self.last_error = Some(format!("Unsupported encoding: {label}"));
            return false;
        };
        let doc = match &mut self.content {
            ContentMode::File { doc, .. } => doc,
            ContentMode::Diff {
                right_doc: Some(doc),
                ..
            } => doc,
            _ => return false,
        };
        if !doc.can_save_with(enc) {
            self.last_error = Some(format!(
                "Some characters cannot be encoded with {}",
                encoding::label(enc)
            ));
            return false;
        }
        doc.set_save_encoding(enc)
    }

    /// Extracts document symbols (functions, methods, types, headings, sections) using
    /// upstream `winc_editor::symbols::symbols` and serializes them as compact JSON.
    pub fn copy_symbols_json(&self) -> Option<String> {
        let doc = match &self.content {
            ContentMode::File { doc, .. } => doc,
            ContentMode::Diff {
                right_doc: Some(doc),
                ..
            } => doc,
            _ => return None,
        };
        let rope = doc.text().rope()?;
        let list = symbols::symbols(rope, doc.highlighter.language());
        let mut out = String::from("[");
        for (idx, sym) in list.iter().enumerate() {
            if idx > 0 {
                out.push(',');
            }
            let kind = match sym.kind {
                SymbolKind::Function => "function",
                SymbolKind::Method => "method",
                SymbolKind::Type => "type",
                SymbolKind::Module => "module",
                SymbolKind::Variable => "variable",
                SymbolKind::Heading => "heading",
                SymbolKind::Section => "section",
            };
            out.push_str("{\"name\":");
            push_json_string(&mut out, &sym.name);
            out.push_str(",\"kind\":\"");
            out.push_str(kind);
            out.push_str("\",\"line\":");
            out.push_str(&(sym.line + 1).to_string());
            out.push_str(",\"col\":");
            out.push_str(&(sym.col + 1).to_string());
            out.push_str(",\"depth\":");
            out.push_str(&sym.depth.to_string());
            if let Some(container) = &sym.container {
                out.push_str(",\"container\":");
                push_json_string(&mut out, container);
            }
            out.push('}');
        }
        out.push(']');
        Some(out)
    }

    /// Jumps to 1-based inclusive `[start_line, end_line]` in file mode,
    /// placing `start_line` near the top of the viewport with context above it
    /// and emphasizing the entire range until cleared or edited.
    pub fn highlight_lines(&mut self, start_line: usize, end_line: usize) {
        if start_line == 0 {
            self.highlighted_lines = None;
            return;
        }
        let visible = self.last_metrics.visible_rows();
        let width = self.width;
        if let ContentMode::File {
            doc,
            preview,
            preview_mode,
            ..
        } = &mut self.content
        {
            if *preview_mode == WincPreviewMode::Preview && preview.is_some() {
                *preview_mode = if width >= 360.0 {
                    WincPreviewMode::Split
                } else {
                    WincPreviewMode::Source
                };
            }
            let line_count = doc.text().line_count().max(1);
            let start_idx = start_line.saturating_sub(1).min(line_count - 1);
            let end_idx = end_line.max(start_line).saturating_sub(1).min(line_count - 1);
            self.highlighted_lines = Some((start_idx, end_idx));
            self.highlighted_revision = doc.revision;

            let pos = doc.text().line_start(start_idx);
            doc.selection = Selection::point(pos);
            doc.goal_cell = None;

            let context = (visible * 0.18).floor().clamp(3.0, 6.0);
            let max_scroll = (line_count as f64 - visible).max(0.0);
            doc.scroll_line = ((start_idx as f64) - context).clamp(0.0, max_scroll);
            doc.scroll_x = 0.0;
        }
    }

    fn active_markdown_ref(&self) -> Option<&MarkdownPreview> {
        match &self.content {
            ContentMode::PreviewOnly {
                preview: PreviewState::Markdown(md),
                ..
            } => Some(md),
            ContentMode::File {
                preview: Some(PreviewState::Markdown(md)),
                ..
            } => Some(md),
            _ => None,
        }
    }

    fn is_inline_markdown(&self) -> bool {
        matches!(
            &self.content,
            ContentMode::PreviewOnly {
                preview: PreviewState::Markdown(md),
                ..
            } if md.inline_mode
        )
    }

    fn is_standalone_markdown_preview(&self) -> bool {
        match &self.content {
            ContentMode::PreviewOnly {
                preview: PreviewState::Markdown(md),
                ..
            } => !md.inline_mode,
            ContentMode::File {
                preview: Some(PreviewState::Markdown(md)),
                preview_mode: WincPreviewMode::Preview,
                ..
            } => !md.inline_mode,
            _ => false,
        }
    }

    fn is_split_markdown(&self) -> bool {
        matches!(
            &self.content,
            ContentMode::File {
                preview: Some(PreviewState::Markdown(md)),
                preview_mode: WincPreviewMode::Split,
                ..
            } if !md.inline_mode
        )
    }

    fn markdown_preview_area(&self) -> Rect {
        let lm = self.last_metrics;
        let width = lm.width.max(120.0);
        let height = lm.height.max(1.0);
        match &self.content {
            ContentMode::File {
                preview_mode: WincPreviewMode::Split,
                split_ratio,
                ..
            } if width >= 360.0 => {
                let div_x = render::split_divider_x(width, *split_ratio);
                Rect::new(div_x + 1.0, 0.0, (width - div_x - 1.0).max(120.0), height)
            }
            _ => Rect::new(0.0, 0.0, width, height),
        }
    }

    fn ensure_markdown_preview_layout(&mut self) {
        let area = self.markdown_preview_area();
        let palette = self.palette;
        let font_size = self.font_size;

        if let ContentMode::File {
            doc,
            preview: Some(prev @ PreviewState::Markdown(_)),
            ..
        } = &mut self.content
        {
            render::sync_preview_with_doc(prev, doc);
        }

        let needs_layout = self
            .active_markdown_ref()
            .is_some_and(|md| !md.inline_mode && md.needs_layout(area, font_size, &palette));
        if !needs_layout {
            return;
        }

        let content = &mut self.content;
        let _ = self.renderer.draw(|frame| {
            let md = match content {
                ContentMode::PreviewOnly {
                    preview: PreviewState::Markdown(md),
                    ..
                } => Some(md),
                ContentMode::File {
                    preview: Some(PreviewState::Markdown(md)),
                    ..
                } => Some(md),
                _ => None,
            };
            if let Some(md) = md {
                md.ensure_layout(frame, area, font_size, &palette);
            }
        });
    }

    fn select_source_match_near_bytes(&mut self, byte_range: std::ops::Range<usize>, occ: usize) {
        let matches = self.search.matches();
        if matches.is_empty() {
            return;
        }
        let Some((char_start, char_end)) = (match &self.content {
            ContentMode::File { doc, .. } => doc.text().rope().map(|rope| {
                let len = rope.len_bytes();
                (
                    rope.byte_to_char(byte_range.start.min(len)),
                    rope.byte_to_char(byte_range.end.min(len)),
                )
            }),
            _ => None,
        }) else {
            return;
        };

        let in_block_start = matches.partition_point(|&(start, _)| start < char_start);
        let in_block_end = matches.partition_point(|&(start, _)| start < char_end);
        let target_idx = if in_block_start < in_block_end {
            in_block_start + occ.min(in_block_end - in_block_start - 1)
        } else {
            in_block_start.min(matches.len() - 1)
        };
        let (from, to) = matches[target_idx];
        self.search.current = Some(target_idx);
        self.apply_source_search_match(from, to);
    }

    fn sync_markdown_preview_to_source_match(&mut self, from: usize) {
        self.ensure_markdown_preview_layout();
        let spec = self.markdown_search_spec();
        let (source_byte, line, total_lines, block_char_start) = match &self.content {
            ContentMode::File {
                doc,
                preview: Some(PreviewState::Markdown(md)),
                ..
            } => {
                let line = doc.text().line_of(from);
                let total_lines = doc.text().line_count();
                let (source_byte, block_char_start) = doc
                    .text()
                    .rope()
                    .map(|rope| {
                        let byte_off = rope.char_to_byte(from.min(rope.len_chars()));
                        let block_start_char = md
                            .source_block_range_at(byte_off)
                            .map(|r| rope.byte_to_char(r.start.min(rope.len_bytes())));
                        (byte_off, block_start_char)
                    })
                    .unwrap_or((0, None));
                (source_byte, line, total_lines, block_char_start)
            }
            _ => return,
        };

        let occurrence_in_block = if let Some(b_start) = block_char_start {
            let matches = self.search.matches();
            let first_in_block = matches.partition_point(|&(s, _)| s < b_start);
            let cur_pos = matches.partition_point(|&(s, _)| s < from);
            cur_pos.saturating_sub(first_in_block)
        } else {
            0
        };

        let mapped = self
            .active_markdown_mut()
            .and_then(|md| md.match_index_for_source_offset(&spec, source_byte, occurrence_in_block));
        self.markdown_active_search_match = mapped;

        let reveal_spec = self.markdown_search_spec();
        if let Some(md) = self.active_markdown_mut() {
            if let Some(idx) = mapped {
                md.scroll_to_search_match(&reveal_spec, idx);
            } else {
                md.sync_scroll_to_source_line(line as f64, total_lines);
            }
        }
    }

    fn current_source_selection(&self) -> (usize, usize) {
        match &self.content {
            ContentMode::File { doc, .. } => (doc.selection.from(), doc.selection.to()),
            ContentMode::Diff {
                right_doc: Some(doc),
                ..
            } => (doc.selection.from(), doc.selection.to()),
            ContentMode::Diff {
                read_selection: Some((_, sel)),
                ..
            } => (sel.from(), sel.to()),
            ContentMode::Merge(merge) => {
                (merge.center_doc.selection.from(), merge.center_doc.selection.to())
            }
            ContentMode::Empty
            | ContentMode::PreviewOnly { .. }
            | ContentMode::Diff { .. }
            | ContentMode::Conversation(_) => (0, 0),
        }
    }

    fn apply_source_search_match(&mut self, from: usize, to: usize) {
        let visible = self.last_metrics.visible_rows();
        match &mut self.content {
            ContentMode::File { doc, .. } => {
                doc.selection = Selection::new(from, to);
                let line_f = doc.text().line_of(from) as f64;
                let line_count = doc.text().line_count().max(1) as f64;
                let max_scroll = (line_count - visible).max(0.0);
                let top_pad = (visible * 0.16).clamp(3.0, 6.0);
                let bot_pad = (visible * 0.14).clamp(2.0, 5.0);
                let above_safe = line_f < doc.scroll_line + top_pad && doc.scroll_line > 0.5;
                let below_safe =
                    line_f + 1.0 > doc.scroll_line + visible - bot_pad && doc.scroll_line < max_scroll - 0.5;
                let off_screen = line_f < doc.scroll_line || line_f + 1.0 > doc.scroll_line + visible;
                if above_safe || below_safe || off_screen {
                    let context = (visible * 0.32).max(3.0);
                    doc.scroll_line = (line_f - context).clamp(0.0, max_scroll);
                }
                self.ensure_caret_visible();
            }
            ContentMode::Diff {
                view,
                right_doc,
                active_side,
                read_selection,
                scroll_line,
                ..
            } => {
                *active_side = RIGHT;
                let line = view.new.text.line_of(from);
                view.reveal_line(RIGHT, line);
                let row = view.row_of(RIGHT, line) as f64;
                let target_pos = view.pos_of(RIGHT, row);
                if target_pos < *scroll_line + 2.0 || target_pos + 2.0 > *scroll_line + visible {
                    *scroll_line = (target_pos - visible * 0.3).max(0.0);
                }
                if let Some(doc) = right_doc.as_mut() {
                    doc.selection = Selection::new(from, to);
                } else {
                    *read_selection = Some((RIGHT, Selection::new(from, to)));
                }
            }
            ContentMode::Merge(merge) => {
                merge.active_pane = 1;
                merge.read_selection = None;
                merge.center_doc.selection = Selection::new(from, to);
                self.ensure_caret_visible();
            }
            ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => {}
        }
    }

    pub fn set_search(&mut self, query: &str, match_case: bool, whole_word: bool, regex: bool) {
        self.search.query = query.to_owned();
        self.search.case_sensitive = match_case;
        self.search.whole_word = whole_word;
        self.search.regex = regex;
        self.markdown_active_search_match = None;

        // Inline Markdown surfaces (e.g. WincInlineMarkdownView) and unified
        // Conversation surfaces coordinate their active match index externally.
        if self.is_inline_markdown() || matches!(self.content, ContentMode::Conversation(_)) {
            if let ContentMode::Conversation(_) = self.content {
                let spec = self.markdown_search_spec();
                if let Some(conv) = self.active_conversation_mut() {
                    let _ = conv.search_match_count(&spec);
                }
            }
            return;
        }

        self.refresh_search_if_active();

        if self.is_standalone_markdown_preview() {
            self.ensure_markdown_preview_layout();
            let spec = self.markdown_search_spec();
            if query.is_empty() {
                if let Some(md) = self.active_markdown_mut() {
                    let _ = md.search_match_count(&spec);
                }
                return;
            }
            let active = self
                .active_markdown_mut()
                .and_then(|md| md.first_search_match_near_viewport(&spec, false));
            self.markdown_active_search_match = active;
            if let Some(idx) = active {
                let reveal_spec = self.markdown_search_spec();
                if let Some(md) = self.active_markdown_mut() {
                    md.scroll_to_search_match(&reveal_spec, idx);
                }
            }
            return;
        }

        if !query.is_empty() && !self.search.matches().is_empty() {
            let (sel_from, _) = self.current_source_selection();
            if let Some((from, to)) = self.search.next_from(sel_from, false) {
                self.apply_source_search_match(from, to);
                if self.is_split_markdown() {
                    self.sync_markdown_preview_to_source_match(from);
                }
            }
        } else if self.is_split_markdown() {
            self.ensure_markdown_preview_layout();
            let spec = self.markdown_search_spec();
            if let Some(md) = self.active_markdown_mut() {
                let _ = md.search_match_count(&spec);
            }
        }
    }

    pub(crate) fn markdown_search_spec(&self) -> preview::MarkdownSearchSpec {
        preview::MarkdownSearchSpec {
            query: self.search.query.clone(),
            case_sensitive: self.search.case_sensitive,
            whole_word: self.search.whole_word,
            regex: self.search.regex,
            active_match: self.markdown_active_search_match,
        }
    }

    pub fn set_markdown_active_match(&mut self, index: i64) {
        self.markdown_active_search_match = (index >= 0).then_some(index as usize);
    }

    pub fn markdown_match_count(&mut self) -> u64 {
        let spec = self.markdown_search_spec();
        self.active_markdown_mut()
            .map_or(0, |md| md.search_match_count(&spec) as u64)
    }

    pub fn markdown_match_rect(&mut self, index: u64) -> Option<Rect> {
        let spec = self.markdown_search_spec();
        self.active_markdown_mut()
            .and_then(|md| md.search_match_rect(&spec, index as usize))
    }

    pub(crate) fn refresh_search_if_active(&mut self) {
        if self.search.query.is_empty() {
            self.search.current = None;
            match &self.content {
                ContentMode::File { doc, .. } => self.search.update(doc),
                ContentMode::Diff {
                    right_doc: Some(doc),
                    ..
                } => self.search.update(doc),
                _ => {}
            }
            return;
        }
        match &self.content {
            ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => {}
            ContentMode::File { doc, .. } => {
                self.search.update(doc);
            }
            ContentMode::Diff {
                view, right_doc, ..
            } => {
                if let Some(doc) = right_doc.as_ref() {
                    self.search.update(doc);
                } else {
                    let temp_doc = Document::snapshot(DocumentId(u64::MAX - 1), view.new.text.clone());
                    self.search.update_snapshot(&temp_doc, RIGHT, &view.new.text);
                }
            }
            ContentMode::Merge(merge) => {
                self.search.update(&merge.center_doc);
            }
        }
    }

    pub fn search_next(&mut self, backwards: bool) {
        if self.search.query.is_empty() {
            return;
        }

        if self.is_standalone_markdown_preview() {
            self.ensure_markdown_preview_layout();
            let spec = self.markdown_search_spec();
            let count = self
                .active_markdown_mut()
                .map_or(0, |md| md.search_match_count(&spec));
            if count == 0 {
                self.markdown_active_search_match = None;
                return;
            }
            let next_idx = match self.markdown_active_search_match {
                Some(cur) if cur < count => {
                    if backwards {
                        if cur == 0 { count - 1 } else { cur - 1 }
                    } else {
                        (cur + 1) % count
                    }
                }
                _ => self
                    .active_markdown_mut()
                    .and_then(|md| md.first_search_match_near_viewport(&spec, backwards))
                    .unwrap_or(0),
            };
            self.markdown_active_search_match = Some(next_idx);
            let reveal_spec = self.markdown_search_spec();
            if let Some(md) = self.active_markdown_mut() {
                md.scroll_to_search_match(&reveal_spec, next_idx);
            }
            return;
        }

        let (sel_from, sel_to) = self.current_source_selection();
        let next_match = if let Some(cur_idx) = self.search.current
            && self.search.is_complete()
            && !self.search.matches().is_empty()
            && self.search.matches().get(cur_idx).copied() == Some((sel_from, sel_to))
        {
            let len = self.search.matches().len();
            let next_idx = if backwards {
                if cur_idx == 0 { len - 1 } else { cur_idx - 1 }
            } else {
                (cur_idx + 1) % len
            };
            self.search.current = Some(next_idx);
            Some(self.search.matches()[next_idx])
        } else {
            let pos = if backwards { sel_from } else { sel_to };
            self.search.next_from(pos, backwards)
        };

        let Some((from, to)) = next_match else {
            return;
        };
        self.apply_source_search_match(from, to);
        if self.is_split_markdown() {
            self.sync_markdown_preview_to_source_match(from);
        }
    }

    pub fn status(&self) -> WincStatus {
        let mut s = WincStatus {
            mode: WincViewMode::Empty,
            is_large_file: false,
            is_dirty: false,
            is_read_only: true,
            can_save: false,
            in_conflict: false,
            deleted_on_disk: self.deleted_on_disk,
            has_selection: false,
            has_preedit: !self.preedit.is_empty(),
            diff_is_identical: false,
            fell_back_from_diff_too_large: false,
            line_count: 0,
            cursor_line: 1,
            cursor_col: 1,
            additions: 0,
            deletions: 0,
            hunk_count: 0,
            current_hunk_index: -1,
            search_matches: self.search.matches().len() as u64,
            search_current: self.search.current.map_or(-1, |i| i as i64),
            search_truncated: self.search.is_truncated(),
            search_has_error: self.search.error().is_some(),
            preview_kind: WincPreviewKind::None,
            preview_mode: WincPreviewMode::Source,
            can_preview: false,
            can_edit_source: false,
            cursor_kind: self.cursor_kind,
            preview_zoom: 1.0,
            media_width: 0,
            media_height: 0,
            page_count: 0,
            current_page: 0,
            sheet_count: 0,
            active_sheet: 0,
            cursor_count: 1,
            word_wrap: self.word_wrap,
            sticky_scroll: self.sticky_scroll,
            minimap: self.minimap,
            has_folds: false,
            blame_gutter_visible: self.blame_gutter_visible,
            inline_blame_visible: self.inline_blame_visible,
            has_blame_data: self.blame.is_some(),
        };

        let fill_preview_meta = |s: &mut WincStatus, prev: &PreviewState| {
            s.preview_kind = prev.kind();
            s.can_preview = true;
            s.can_edit_source = prev.supports_source();
            match prev {
                PreviewState::Markdown(md) => {
                    if md.selected_text().is_some() {
                        s.has_selection = true;
                    }
                }
                PreviewState::Picture(pic) => {
                    s.preview_zoom = pic.effective_zoom();
                    let (w, h) = pic.dimensions();
                    s.media_width = w;
                    s.media_height = h;
                }
                PreviewState::Table(tbl) => {
                    s.sheet_count = tbl.table.sheets.len() as u32;
                    s.active_sheet = tbl.active_sheet as u32;
                }
                PreviewState::Pdf(pdf_prev) => {
                    s.preview_zoom = pdf_prev.effective_zoom();
                    s.page_count = pdf_prev.page_count() as u32;
                    s.current_page = pdf_prev.current_page() as u32;
                }
            }
        };

        match &self.content {
            ContentMode::Empty => {}
            ContentMode::PreviewOnly { preview, .. } => {
                s.mode = WincViewMode::File;
                s.preview_mode = WincPreviewMode::Preview;
                s.is_read_only = true;
                s.can_save = false;
                fill_preview_meta(&mut s, preview);
                if let PreviewState::Markdown(md) = preview
                    && let Some(md_line) = md.cursor_source_line()
                {
                    s.cursor_line = md_line as u64;
                }
            }
            ContentMode::File {
                doc,
                fell_back_from_diff_too_large,
                preview,
                preview_mode,
                ..
            } => {
                let (line, col) = doc.text().pos_to_line_col(doc.selection.head);
                s.mode = WincViewMode::File;
                s.is_large_file = doc.is_large();
                s.is_dirty = doc.is_dirty();
                s.is_read_only = doc.readonly || doc.is_locked();
                s.can_save = doc.path.is_some() && !doc.readonly;
                s.in_conflict = doc.in_conflict();
                s.has_selection = !doc.selection.is_empty();
                s.fell_back_from_diff_too_large = *fell_back_from_diff_too_large;
                s.line_count = doc.text().line_count() as u64;
                s.cursor_line = line as u64 + 1;
                s.cursor_col = col as u64 + 1;
                s.cursor_count = (1 + doc.extra_selections().len()) as u32;
                s.has_folds = !doc.folds().is_empty();
                s.preview_mode = *preview_mode;
                s.can_edit_source = true;
                if let Some(prev) = preview.as_ref() {
                    fill_preview_meta(&mut s, prev);
                    if let PreviewState::Markdown(md) = prev {
                        let use_preview_cursor = *preview_mode == WincPreviewMode::Preview
                            || (*preview_mode == WincPreviewMode::Split
                                && (md.selected_text().is_some()
                                    || matches!(self.drag, DragState::Preview)));
                        if use_preview_cursor
                            && let Some(md_line) = md.cursor_source_line()
                        {
                            s.cursor_line = md_line as u64;
                        }
                    }
                }
            }
            ContentMode::Diff {
                view,
                right_doc,
                layout,
                active_side,
                read_selection,
                scroll_line,
                ..
            } => {
                let (additions, deletions) = view.stats();
                s.mode = match layout {
                    DiffLayout::SideBySide => WincViewMode::DiffSideBySide,
                    DiffLayout::Inline => WincViewMode::DiffInline,
                };
                s.diff_is_identical = view.is_identical();
                s.additions = additions as u64;
                s.deletions = deletions as u64;
                s.hunk_count = view.hunks.len() as u64;
                s.current_hunk_index = view.current_hunk(*scroll_line).map_or(-1, |i| i as i64);
                s.line_count = view.new.text.line_count() as u64;
                if let Some(doc) = right_doc.as_ref() {
                    s.is_dirty = doc.is_dirty();
                    s.is_read_only = doc.readonly || doc.is_locked();
                    s.can_save = doc.path.is_some() && !doc.readonly;
                    s.in_conflict = doc.in_conflict();
                    s.has_selection = !doc.selection.is_empty()
                        || read_selection.is_some_and(|(_, sel)| !sel.is_empty());
                    s.cursor_count = (1 + doc.extra_selections().len()) as u32;
                    if let Some((side, sel)) = read_selection
                        && *active_side == *side
                    {
                        let (line, col) = view.side(*side).text.pos_to_line_col(sel.head);
                        s.cursor_line = line as u64 + 1;
                        s.cursor_col = col as u64 + 1;
                    } else {
                        let (line, col) = doc.text().pos_to_line_col(doc.selection.head);
                        s.cursor_line = line as u64 + 1;
                        s.cursor_col = col as u64 + 1;
                    }
                } else {
                    s.is_read_only = true;
                    s.can_save = false;
                    s.has_selection = read_selection.is_some_and(|(_, sel)| !sel.is_empty());
                    if let Some((side, sel)) = read_selection {
                        let (line, col) = view.side(*side).text.pos_to_line_col(sel.head);
                        s.cursor_line = line as u64 + 1;
                        s.cursor_col = col as u64 + 1;
                    }
                }
            }
            ContentMode::Merge(merge) => {
                let (line, col) = merge
                    .center_doc
                    .text()
                    .pos_to_line_col(merge.center_doc.selection.head);
                s.mode = WincViewMode::MergeThreeWay;
                s.is_dirty = merge.has_unsaved_changes();
                s.is_read_only = false;
                s.can_save = false;
                s.has_selection = !merge.center_doc.selection.is_empty()
                    || merge.read_selection.is_some_and(|(_, sel)| !sel.is_empty());
                s.line_count = merge.center_doc.text().line_count() as u64;
                s.cursor_line = line as u64 + 1;
                s.cursor_col = col as u64 + 1;
                s.hunk_count = merge.total_conflicts() as u64;
            }
            ContentMode::Conversation(conv) => {
                s.mode = WincViewMode::Conversation;
                s.is_read_only = true;
                s.can_save = false;
                s.has_selection = conv.has_selection();
                if self.search.query.is_empty() {
                    s.search_matches = 0;
                    s.search_current = -1;
                    s.search_truncated = false;
                    s.search_has_error = false;
                } else {
                    let count = conv.cached_search_match_count();
                    s.search_matches = count as u64;
                    s.search_current = self
                        .markdown_active_search_match
                        .filter(|&i| i < count)
                        .map_or(-1, |i| i as i64);
                    s.search_truncated = false;
                    s.search_has_error = conv.cached_search_has_error();
                }
            }
        }

        if self.is_standalone_markdown_preview()
            && let Some(md) = self.active_markdown_ref()
        {
            if self.search.query.is_empty() {
                s.search_matches = 0;
                s.search_current = -1;
                s.search_truncated = false;
                s.search_has_error = false;
            } else {
                let count = md.cached_search_match_count();
                s.search_matches = count as u64;
                s.search_current = self
                    .markdown_active_search_match
                    .filter(|&i| i < count)
                    .map_or(-1, |i| i as i64);
                s.search_truncated = false;
                s.search_has_error = md.cached_search_has_error();
            }
        }

        s
    }

    pub fn language_name(&self) -> &str {
        match &self.content {
            ContentMode::Empty => "",
            ContentMode::PreviewOnly { preview, .. } => match preview.kind() {
                WincPreviewKind::Image => "Image",
                WincPreviewKind::Pdf => "PDF",
                WincPreviewKind::Table => "Spreadsheet",
                WincPreviewKind::Document => "Document",
                _ => "Preview",
            },
            ContentMode::File { doc, .. } => doc.highlighter.language().name,
            ContentMode::Diff { view, .. } => view.new.highlighter.language().name,
            ContentMode::Merge(merge) => merge.language.name,
            ContentMode::Conversation(_) => "Conversation",
        }
    }

    pub fn encoding_name(&self) -> &str {
        match &self.content {
            ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => "",
            ContentMode::File { doc, .. } => encoding::label(doc.encoding),
            ContentMode::Diff {
                right_doc: Some(doc),
                ..
            } => encoding::label(doc.encoding),
            ContentMode::Diff { .. } | ContentMode::Merge(_) => "UTF-8",
        }
    }

    pub fn line_ending_name(&self) -> &str {
        match &self.content {
            ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => "",
            ContentMode::File { doc, .. } => doc.line_ending.label(),
            ContentMode::Diff {
                right_doc: Some(doc),
                ..
            } => doc.line_ending.label(),
            ContentMode::Diff { view, .. } => LineEnding::detect(&view.new.text).label(),
            ContentMode::Merge(merge) => {
                if merge.line_ending == "\r\n" {
                    "CRLF"
                } else {
                    "LF"
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// C ABI exports
// ---------------------------------------------------------------------------

fn str_from_c<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    // SAFETY: Caller passes a valid NUL-terminated UTF-8 C string or NULL.
    unsafe { CStr::from_ptr(ptr) }.to_str().ok()
}

fn cstring_into_raw(s: &str) -> *mut c_char {
    let clean = s.replace('\0', "");
    CString::new(clean)
        .map(CString::into_raw)
        .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_new(
    width: f32,
    height: f32,
    scale: f32,
    dark: bool,
    font_size: f32,
) -> *mut WincEmbed {
    match WincEmbed::new(width, height, scale, dark, font_size) {
        Ok(embed) => Box::into_raw(Box::new(embed)),
        Err(_) => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_free(handle: *mut WincEmbed) {
    if !handle.is_null() {
        // SAFETY: `handle` was allocated by `winc_embed_new`.
        unsafe {
            drop(Box::from_raw(handle));
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_resize(handle: *mut WincEmbed, width: f32, height: f32, scale: f32) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.resize(width, height, scale);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_theme(handle: *mut WincEmbed, dark: bool) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_theme(dark);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_theme_background(
    handle: *mut WincEmbed,
    use_custom_bg: bool,
    bg_rgb: u32,
) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    let custom_bg = if use_custom_bg { Some(bg_rgb) } else { None };
    embed.set_theme_background(custom_bg);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_focused(handle: *mut WincEmbed, focused: bool) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.focused = focused;
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_caret_visible(handle: *mut WincEmbed, visible: bool) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.caret_visible = visible;
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_open_file(handle: *mut WincEmbed, path_utf8: *const c_char) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    let Some(path) = str_from_c(path_utf8) else {
        return false;
    };
    embed.open_file(Path::new(path), false)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_open_file_with_mode(
    handle: *mut WincEmbed,
    path_utf8: *const c_char,
    initial_mode: WincPreviewMode,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    let Some(path) = str_from_c(path_utf8) else {
        return false;
    };
    embed.open_file_with_mode(Path::new(path), false, Some(initial_mode))
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_open_image_bytes(
    handle: *mut WincEmbed,
    bytes: *const u8,
    len: usize,
    display_name_utf8: *const c_char,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    if bytes.is_null() || len == 0 {
        return false;
    }
    let slice = unsafe { std::slice::from_raw_parts(bytes, len) };
    let display_name = str_from_c(display_name_utf8).unwrap_or("image");
    embed.open_image_bytes(slice, display_name)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_open_image_rgba(
    handle: *mut WincEmbed,
    rgba: *const u8,
    rgba_len: usize,
    width: u32,
    height: u32,
    transparent: bool,
    density: u32,
    file_size: u64,
    display_name_utf8: *const c_char,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    if rgba.is_null() || rgba_len == 0 {
        return false;
    }
    let slice = unsafe { std::slice::from_raw_parts(rgba, rgba_len) };
    let display_name = str_from_c(display_name_utf8).unwrap_or("image");
    embed.open_image_rgba(
        slice,
        width,
        height,
        transparent,
        density,
        file_size,
        display_name,
    )
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_preview_mode(handle: *mut WincEmbed, mode: WincPreviewMode) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_preview_mode(mode);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_split_ratio(handle: *mut WincEmbed, ratio: f32) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_split_ratio(ratio);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_zoom(handle: *mut WincEmbed, zoom: f32) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_zoom(zoom);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_zoom_by(handle: *mut WincEmbed, factor: f32) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.zoom_by(factor);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_active_sheet(handle: *mut WincEmbed, index: u32) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_active_sheet(index as usize);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_copy_sheet_name(
    handle: *const WincEmbed,
    index: u32,
) -> *mut c_char {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return std::ptr::null_mut();
    };
    embed
        .sheet_name(index as usize)
        .map(|s| cstring_into_raw(&s))
        .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_open_markdown_text(
    handle: *mut WincEmbed,
    markdown_utf8: *const c_char,
    base_dir_utf8: *const c_char,
    inline_mode: bool,
    use_custom_bg: bool,
    bg_rgb: u32,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    let text = str_from_c(markdown_utf8).unwrap_or("");
    let base_dir = str_from_c(base_dir_utf8)
        .filter(|s| !s.is_empty())
        .map(PathBuf::from);
    let custom_bg = if use_custom_bg { Some(bg_rgb) } else { None };
    embed.open_markdown_text(text, base_dir, inline_mode, custom_bg)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_markdown_background(
    handle: *mut WincEmbed,
    use_custom_bg: bool,
    bg_rgb: u32,
) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    let custom_bg = if use_custom_bg { Some(bg_rgb) } else { None };
    embed.set_markdown_background(custom_bg);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_markdown_content_height(handle: *mut WincEmbed, width: f32) -> f32 {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return 0.0;
    };
    embed.markdown_content_height(width)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_markdown_scroll_y(handle: *mut WincEmbed, scroll_y: f32) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_markdown_scroll_y(scroll_y);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_markdown_hscroll(
    handle: *mut WincEmbed,
    dx: f32,
    x: f32,
    y: f32,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    embed.markdown_hscroll(dx, x, y)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_take_action(
    handle: *mut WincEmbed,
    out_kind: *mut WincActionKind,
) -> *mut c_char {
    if !out_kind.is_null() {
        unsafe { *out_kind = WincActionKind::None };
    }
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return std::ptr::null_mut();
    };
    let Some(action) = embed.take_action() else {
        return std::ptr::null_mut();
    };
    if !out_kind.is_null() {
        unsafe { *out_kind = action.kind };
    }
    cstring_into_raw(&action.payload)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_open_diff(
    handle: *mut WincEmbed,
    old_bytes: *const u8,
    old_len: usize,
    old_missing: bool,
    new_path_utf8: *const c_char,
    new_bytes: *const u8,
    new_len: usize,
    new_missing: bool,
    display_name_utf8: *const c_char,
    layout: WincDiffLayout,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    let old = if !old_bytes.is_null() && old_len > 0 {
        Some(unsafe { std::slice::from_raw_parts(old_bytes, old_len) })
    } else if !old_missing {
        Some(&[][..])
    } else {
        None
    };
    let new_b = if !new_bytes.is_null() && new_len > 0 {
        Some(unsafe { std::slice::from_raw_parts(new_bytes, new_len) })
    } else {
        None
    };
    let new_path = str_from_c(new_path_utf8).map(Path::new);
    let display_name = str_from_c(display_name_utf8).unwrap_or("");
    embed.open_diff(
        old,
        old_missing,
        new_path,
        new_b,
        new_missing,
        display_name,
        layout.into(),
    )
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_open_memory_diff(
    handle: *mut WincEmbed,
    old_bytes: *const u8,
    old_len: usize,
    new_bytes: *const u8,
    new_len: usize,
    display_name_utf8: *const c_char,
    layout: WincDiffLayout,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    let old = if !old_bytes.is_null() && old_len > 0 {
        Some(unsafe { std::slice::from_raw_parts(old_bytes, old_len) })
    } else {
        Some(&[][..])
    };
    let new_b = if !new_bytes.is_null() && new_len > 0 {
        Some(unsafe { std::slice::from_raw_parts(new_bytes, new_len) })
    } else {
        Some(&[][..])
    };
    let display_name = str_from_c(display_name_utf8).unwrap_or("");
    embed.open_diff(old, false, None, new_b, false, display_name, layout.into())
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_open_merge(
    handle: *mut WincEmbed,
    base_bytes: *const u8,
    base_len: usize,
    ours_bytes: *const u8,
    ours_len: usize,
    theirs_bytes: *const u8,
    theirs_len: usize,
    display_name_utf8: *const c_char,
    left_title_utf8: *const c_char,
    center_title_utf8: *const c_char,
    right_title_utf8: *const c_char,
    auto_apply_non_conflicting: bool,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    let slice = |ptr: *const u8, len: usize| -> Option<&[u8]> {
        if ptr.is_null() {
            None
        } else {
            Some(unsafe { std::slice::from_raw_parts(ptr, len) })
        }
    };
    let display_name = str_from_c(display_name_utf8).unwrap_or("");
    let left_title = str_from_c(left_title_utf8).unwrap_or("Local Changes (Yours)");
    let center_title = str_from_c(center_title_utf8).unwrap_or("Merge Result");
    let right_title = str_from_c(right_title_utf8).unwrap_or("Incoming Changes (Theirs)");
    embed.open_merge(
        slice(base_bytes, base_len),
        slice(ours_bytes, ours_len),
        slice(theirs_bytes, theirs_len),
        display_name,
        left_title,
        center_title,
        right_title,
        auto_apply_non_conflicting,
    )
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_merge_status(handle: *const WincEmbed) -> WincMergeStatus {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return WincMergeStatus::default();
    };
    embed.merge_status()
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_merge_action(
    handle: *mut WincEmbed,
    action: WincMergeAction,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    embed.run_merge_action(action)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_diff_layout(handle: *mut WincEmbed, layout: WincDiffLayout) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_diff_layout(layout.into());
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_move_hunk(handle: *mut WincEmbed, delta: i32) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    embed.move_hunk(delta)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_jump_to_hunk(handle: *mut WincEmbed, index: u64) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.jump_to_hunk(index as usize);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_highlight_lines(
    handle: *mut WincEmbed,
    start_line: u64,
    end_line: u64,
) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.highlight_lines(start_line as usize, end_line as usize);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_goto_line(
    handle: *mut WincEmbed,
    line_1based: u64,
    col_1based: u64,
) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.goto_line(line_1based as usize, col_1based as usize);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_word_wrap(handle: *mut WincEmbed, enabled: bool) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_word_wrap(enabled);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_sticky_scroll(handle: *mut WincEmbed, enabled: bool) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_sticky_scroll(enabled);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_minimap(handle: *mut WincEmbed, enabled: bool) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_minimap(enabled);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_blame_gutter_visible(handle: *mut WincEmbed, visible: bool) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_blame_gutter_visible(visible);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_inline_blame_visible(handle: *mut WincEmbed, visible: bool) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_inline_blame_visible(visible);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_blame_wire(handle: *mut WincEmbed, wire_utf8: *const c_char) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_blame_wire(str_from_c(wire_utf8));
}

static SHARED_GIT: OnceLock<Option<Git>> = OnceLock::new();

#[unsafe(no_mangle)]
pub extern "C" fn winc_run_git_blame_wire(
    root_utf8: *const c_char,
    path_utf8: *const c_char,
    contents_utf8: *const c_char,
    out_wire: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> bool {
    if !out_wire.is_null() {
        unsafe { *out_wire = std::ptr::null_mut() };
    }
    if !out_error.is_null() {
        unsafe { *out_error = std::ptr::null_mut() };
    }
    let Some(root_str) = str_from_c(root_utf8).filter(|s| !s.is_empty()) else {
        if !out_error.is_null() {
            unsafe { *out_error = cstring_into_raw("File is not inside a Git repository") };
        }
        return false;
    };
    let Some(path_str) = str_from_c(path_utf8).filter(|s| !s.is_empty()) else {
        if !out_error.is_null() {
            unsafe { *out_error = cstring_into_raw("Missing file path") };
        }
        return false;
    };
    let contents = str_from_c(contents_utf8).unwrap_or("");
    let git = SHARED_GIT.get_or_init(|| {
        let formatter = SHARED_FORMATTER.get_or_init(Formatter::default);
        Git::find(formatter.shell()).ok()
    });
    let Some(git) = git.as_ref() else {
        if !out_error.is_null() {
            unsafe { *out_error = cstring_into_raw("Git executable not found") };
        }
        return false;
    };
    let cancel = Cancel::default();
    match git.blame(
        Path::new(root_str),
        Path::new(path_str),
        contents.as_bytes().to_vec(),
        &cancel,
    ) {
        Ok(blame) => {
            let wire = encode_blame_wire(&blame);
            if !out_wire.is_null() {
                unsafe { *out_wire = cstring_into_raw(&wire) };
            }
            true
        }
        Err(err) => {
            if !out_error.is_null() {
                unsafe { *out_error = cstring_into_raw(&err) };
            }
            false
        }
    }
}

pub(crate) fn encode_blame_wire(blame: &Blame) -> String {
    use std::fmt::Write as _;
    let sanitize = |s: &str| -> String {
        s.chars()
            .map(|c| if c == '\t' || c == '\n' || c == '\r' { ' ' } else { c })
            .collect()
    };
    let mut out = String::with_capacity(blame.commits.len() * 64 + blame.lines.len() * 4 + 32);
    let _ = writeln!(out, "WBL1");
    let _ = writeln!(out, "{}", blame.commits.len());
    for c in &blame.commits {
        let _ = writeln!(
            out,
            "{}\t{}\t{}\t{}\t{}",
            sanitize(&c.oid),
            c.time,
            if c.uncommitted { 1 } else { 0 },
            sanitize(&c.author),
            sanitize(&c.summary)
        );
    }
    for (idx, &line_commit) in blame.lines.iter().enumerate() {
        if idx > 0 {
            out.push(',');
        }
        let _ = write!(out, "{line_commit}");
    }
    out
}

pub(crate) fn decode_blame_wire(wire: &str) -> Option<Blame> {
    let mut lines = wire.lines();
    if lines.next()? != "WBL1" {
        return None;
    }
    let commit_count: usize = lines.next()?.parse().ok()?;
    if commit_count > 200_000 {
        return None;
    }
    let mut commits = Vec::with_capacity(commit_count);
    for _ in 0..commit_count {
        let row = lines.next()?;
        let mut parts = row.splitn(5, '\t');
        let oid = parts.next()?.to_owned();
        let time: i64 = parts.next()?.parse().ok()?;
        let uncommitted = parts.next()? == "1";
        let author = parts.next()?.to_owned();
        let summary = parts.next().unwrap_or("").to_owned();
        commits.push(BlameCommit {
            oid,
            author,
            time,
            offset: 0,
            summary,
            uncommitted,
        });
    }
    let mut line_indices = Vec::new();
    if let Some(indices_line) = lines.next()
        && !indices_line.is_empty()
    {
        for tok in indices_line.split(',') {
            if let Ok(idx) = tok.parse::<u32>() {
                line_indices.push(idx);
            }
        }
    }
    Some(Blame {
        commits,
        lines: line_indices,
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_line_ending(handle: *mut WincEmbed, crlf: bool) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    embed.set_line_ending(crlf)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_reopen_with_encoding(
    handle: *mut WincEmbed,
    encoding_label_utf8: *const c_char,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    let Some(label) = str_from_c(encoding_label_utf8) else {
        return false;
    };
    embed.reopen_with_encoding(label)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_save_encoding(
    handle: *mut WincEmbed,
    encoding_label_utf8: *const c_char,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    let Some(label) = str_from_c(encoding_label_utf8) else {
        return false;
    };
    embed.set_save_encoding(label)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_copy_symbols_json(handle: *const WincEmbed) -> *mut c_char {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return std::ptr::null_mut();
    };
    embed
        .copy_symbols_json()
        .map(|s| cstring_into_raw(&s))
        .unwrap_or(std::ptr::null_mut())
}

static SHARED_FORMATTER: OnceLock<Formatter> = OnceLock::new();

#[unsafe(no_mangle)]
pub extern "C" fn winc_format_text_external(
    path_utf8: *const c_char,
    root_utf8: *const c_char,
    text_utf8: *const c_char,
    crlf: bool,
    out_formatted: *mut *mut c_char,
    out_tool_name: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> bool {
    if !out_formatted.is_null() {
        unsafe { *out_formatted = std::ptr::null_mut() };
    }
    if !out_tool_name.is_null() {
        unsafe { *out_tool_name = std::ptr::null_mut() };
    }
    if !out_error.is_null() {
        unsafe { *out_error = std::ptr::null_mut() };
    }

    let Some(path_str) = str_from_c(path_utf8) else {
        if !out_error.is_null() {
            unsafe { *out_error = cstring_into_raw("Missing file path") };
        }
        return false;
    };
    let Some(text) = str_from_c(text_utf8) else {
        if !out_error.is_null() {
            unsafe { *out_error = cstring_into_raw("Missing document text") };
        }
        return false;
    };
    let path = Path::new(path_str);
    let root = str_from_c(root_utf8)
        .filter(|s| !s.is_empty())
        .map(Path::new);
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(path_str);
    let language = winc_syntax::detect(file_name);
    let plan = match Plan::new(language, path, root, None) {
        Ok(p) => p,
        Err(err) => {
            if !out_error.is_null() {
                unsafe { *out_error = cstring_into_raw(&err.to_string()) };
            }
            return false;
        }
    };

    let mut rope = Rope::from_str(text);
    let job = Job {
        plan,
        text: rope.clone(),
        line_ending: if crlf { LineEnding::CrLf } else { LineEnding::Lf },
        timeout: Duration::from_secs(10),
    };
    let formatter = SHARED_FORMATTER.get_or_init(Formatter::default);
    let cancel = Cancel::default();
    match formatter.run(job, &cancel) {
        Ok(formatted) => {
            for change in &formatted.changes {
                let end = change.start + change.removed.chars().count();
                rope.remove(change.start..end);
                rope.insert(change.start, &change.inserted);
            }
            if !out_formatted.is_null() {
                unsafe { *out_formatted = cstring_into_raw(&rope.to_string()) };
            }
            if !out_tool_name.is_null() {
                unsafe { *out_tool_name = cstring_into_raw(&formatted.tool) };
            }
            true
        }
        Err(err) => {
            if !out_error.is_null() {
                unsafe { *out_error = cstring_into_raw(&err.to_string()) };
            }
            false
        }
    }
}

fn push_json_string(out: &mut String, s: &str) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                use std::fmt::Write as _;
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_render(handle: *mut WincEmbed) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    render_embed(embed)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_pixels(
    handle: *const WincEmbed,
    out_ptr: *mut *const u32,
    out_width: *mut u32,
    out_height: *mut u32,
) -> bool {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return false;
    };
    let Some(img) = embed.renderer.image() else {
        return false;
    };
    if img.pixels.is_empty() || img.width == 0 || img.height == 0 {
        return false;
    }
    if !out_ptr.is_null() {
        unsafe { *out_ptr = img.pixels.as_ptr() };
    }
    if !out_width.is_null() {
        unsafe { *out_width = img.width };
    }
    if !out_height.is_null() {
        unsafe { *out_height = img.height };
    }
    true
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_command(
    handle: *mut WincEmbed,
    cmd: WincCommand,
    extend: bool,
    word: bool,
) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.handle_command(cmd, extend, word);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_insert_text(handle: *mut WincEmbed, text_utf8: *const c_char) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    if let Some(text) = str_from_c(text_utf8) {
        embed.handle_insert_text(text);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_paste(handle: *mut WincEmbed, text_utf8: *const c_char) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    if let Some(text) = str_from_c(text_utf8) {
        embed.handle_paste(text);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_preedit(handle: *mut WincEmbed, text_utf8: *const c_char) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.preedit = str_from_c(text_utf8).unwrap_or("").to_owned();
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_clear_selection(handle: *mut WincEmbed) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.clear_selection();
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_save(handle: *mut WincEmbed) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    embed.save()
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_sync_with_disk(handle: *mut WincEmbed) -> WincDiskSyncResult {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return WincDiskSyncResult::Unchanged;
    };
    embed.sync_with_disk()
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_check_overwrite(handle: *mut WincEmbed) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    embed.check_overwrite()
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_take_disk_version(handle: *mut WincEmbed) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    embed.take_disk_version()
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_keep_mine(handle: *mut WincEmbed) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.keep_mine();
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_copy_disk_text(handle: *const WincEmbed) -> *mut c_char {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return std::ptr::null_mut();
    };
    embed
        .copy_disk_text()
        .map(|s| cstring_into_raw(&s))
        .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_copy_selection(handle: *const WincEmbed) -> *mut c_char {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return std::ptr::null_mut();
    };
    embed
        .copy_selection()
        .map(|s| cstring_into_raw(&s))
        .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_cut_selection(handle: *mut WincEmbed) -> *mut c_char {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return std::ptr::null_mut();
    };
    embed
        .cut_selection()
        .map(|s| cstring_into_raw(&s))
        .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_copy_all_text(
    handle: *const WincEmbed,
    max_bytes: usize,
) -> *mut c_char {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return std::ptr::null_mut();
    };
    if let ContentMode::Conversation(conv) = &embed.content {
        return cstring_into_raw(&conv.copy_all_text(max_bytes));
    }
    if let ContentMode::PreviewOnly {
        preview: PreviewState::Markdown(md),
        ..
    } = &embed.content
    {
        let src = md.source_text();
        if src.len() <= max_bytes {
            return cstring_into_raw(src);
        }
        return std::ptr::null_mut();
    }
    if let ContentMode::Diff {
        view,
        right_doc,
        active_side,
        read_selection,
        ..
    } = &embed.content
    {
        if let Some((side, _)) = read_selection
            && (*active_side == *side || right_doc.is_none())
        {
            let rope = &view.side(*side).text;
            if rope.len_bytes() <= max_bytes {
                return cstring_into_raw(&rope.to_string());
            }
            return std::ptr::null_mut();
        }
        if right_doc.is_none() {
            let rope = &view.side(*active_side).text;
            if rope.len_bytes() <= max_bytes {
                return cstring_into_raw(&rope.to_string());
            }
            return std::ptr::null_mut();
        }
    }
    let doc = match &embed.content {
        ContentMode::File { doc, .. } => Some(doc),
        ContentMode::Diff { right_doc, .. } => right_doc.as_ref(),
        ContentMode::Merge(merge) => Some(&merge.center_doc),
        ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => None,
    };
    let Some(doc) = doc else {
        return std::ptr::null_mut();
    };
    if doc.is_large() {
        return std::ptr::null_mut();
    }
    let Some(rope) = doc.text().rope() else {
        return std::ptr::null_mut();
    };
    if rope.len_bytes() > max_bytes {
        return std::ptr::null_mut();
    }
    cstring_into_raw(&rope.to_string())
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_replace_all_text(
    handle: *mut WincEmbed,
    text_utf8: *const c_char,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    let Some(text) = str_from_c(text_utf8) else {
        return false;
    };
    let page_lines = embed.last_metrics.visible_rows().floor().max(1.0) as usize;
    let tab_width = embed.tab_width;
    let changed = match &mut embed.content {
        ContentMode::File { doc, .. } => {
            if doc.readonly || doc.is_large() {
                return false;
            }
            doc.execute(winc_editor::Command::SelectAll, page_lines, tab_width);
            doc.execute(winc_editor::Command::Paste(text.to_owned()), page_lines, tab_width);
            doc.selection = Selection::point(0);
            doc.scroll_line = 0.0;
            doc.scroll_x = 0.0;
            true
        }
        ContentMode::Diff {
            view,
            right_doc,
            active_side,
            read_selection,
            ..
        } => {
            let Some(doc) = right_doc.as_mut() else {
                return false;
            };
            if doc.readonly || doc.is_large() {
                return false;
            }
            *active_side = RIGHT;
            *read_selection = None;
            let rev_before = doc.revision;
            doc.execute(winc_editor::Command::SelectAll, page_lines, tab_width);
            doc.execute(winc_editor::Command::Paste(text.to_owned()), page_lines, tab_width);
            doc.selection = Selection::point(0);
            if doc.revision != rev_before
                && let Some(rope) = doc.text().rope()
            {
                view.set_new_text(rope.clone());
            }
            true
        }
        ContentMode::Merge(_)
        | ContentMode::Empty
        | ContentMode::PreviewOnly { .. }
        | ContentMode::Conversation(_) => false,
    };
    if changed {
        embed.preedit.clear();
        embed.refresh_search_if_active();
    }
    changed
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_mouse_down(
    handle: *mut WincEmbed,
    x: f32,
    y: f32,
    click_count: u32,
    shift: bool,
) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.handle_mouse_down_with_mods(x, y, click_count, shift, false, false);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_mouse_down_with_mods(
    handle: *mut WincEmbed,
    x: f32,
    y: f32,
    click_count: u32,
    shift: bool,
    alt: bool,
    cmd: bool,
) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.handle_mouse_down_with_mods(x, y, click_count, shift, alt, cmd);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_mouse_drag(handle: *mut WincEmbed, x: f32, y: f32) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.handle_mouse_drag(x, y);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_mouse_up(handle: *mut WincEmbed) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.handle_mouse_up();
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_mouse_move(handle: *mut WincEmbed, x: f32, y: f32) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.handle_mouse_move_with_mods(x, y, false);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_mouse_move_with_mods(
    handle: *mut WincEmbed,
    x: f32,
    y: f32,
    cmd: bool,
) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.handle_mouse_move_with_mods(x, y, cmd);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_scroll(handle: *mut WincEmbed, dx: f32, dy: f32) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.handle_scroll(dx, dy);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_scroll_with_mods(
    handle: *mut WincEmbed,
    dx: f32,
    dy: f32,
    zoom_modifier: bool,
) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.handle_scroll_with_mods(dx, dy, zoom_modifier);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_search(
    handle: *mut WincEmbed,
    query_utf8: *const c_char,
    match_case: bool,
    whole_word: bool,
    regex: bool,
) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    let query = str_from_c(query_utf8).unwrap_or("");
    embed.set_search(query, match_case, whole_word, regex);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_search_next(handle: *mut WincEmbed, backwards: bool) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.search_next(backwards);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_replace_current(
    handle: *mut WincEmbed,
    replacement_utf8: *const c_char,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    let replacement = str_from_c(replacement_utf8).unwrap_or("");
    embed.replace_current(replacement)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_replace_all(
    handle: *mut WincEmbed,
    replacement_utf8: *const c_char,
) -> u64 {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return 0;
    };
    let replacement = str_from_c(replacement_utf8).unwrap_or("");
    embed.replace_all(replacement) as u64
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_set_markdown_active_match(
    handle: *mut WincEmbed,
    match_index: i64,
) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.set_markdown_active_match(match_index);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_markdown_match_count(handle: *mut WincEmbed) -> u64 {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return 0;
    };
    embed.markdown_match_count()
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_markdown_match_rect(
    handle: *mut WincEmbed,
    match_index: u64,
) -> WincRect {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return WincRect::default();
    };
    embed
        .markdown_match_rect(match_index)
        .map_or_else(WincRect::default, |r| WincRect {
            x: r.x,
            y: r.y,
            w: r.w,
            h: r.h,
        })
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_open_conversation(
    handle: *mut WincEmbed,
    wire_bytes: *const u8,
    wire_len: usize,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    if wire_bytes.is_null() || wire_len == 0 {
        return false;
    }
    let slice = unsafe { std::slice::from_raw_parts(wire_bytes, wire_len) };
    embed.open_conversation(slice)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_update_conversation(
    handle: *mut WincEmbed,
    wire_bytes: *const u8,
    wire_len: usize,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    if wire_bytes.is_null() || wire_len == 0 {
        return false;
    }
    let slice = unsafe { std::slice::from_raw_parts(wire_bytes, wire_len) };
    embed.update_conversation(slice)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_conversation_measure_height(
    handle: *mut WincEmbed,
    width: f32,
) -> f32 {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return 1.0;
    };
    embed.conversation_measure_height(width)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_conversation_set_scroll_y(handle: *mut WincEmbed, scroll_y: f32) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.conversation_set_scroll_y(scroll_y);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_conversation_set_spinner_phase(handle: *mut WincEmbed, phase: f32) {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return;
    };
    embed.conversation_set_spinner_phase(phase);
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_conversation_has_spinner(handle: *const WincEmbed) -> bool {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return false;
    };
    embed.conversation_has_spinner()
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_conversation_hscroll(
    handle: *mut WincEmbed,
    dx: f32,
    mouse_x: f32,
    mouse_y: f32,
) -> bool {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    embed.conversation_hscroll(dx, mouse_x, mouse_y)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_conversation_hit_context(
    handle: *const WincEmbed,
    x: f32,
    y: f32,
) -> *mut c_char {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return std::ptr::null_mut();
    };
    embed
        .conversation_hit_context(x, y)
        .map(|s| cstring_into_raw(&s))
        .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_conversation_hovered_code(handle: *const WincEmbed) -> *mut c_char {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return std::ptr::null_mut();
    };
    embed
        .conversation_hovered_code()
        .map(|s| cstring_into_raw(&s))
        .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_conversation_search_match_count(handle: *mut WincEmbed) -> u64 {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return 0;
    };
    embed.conversation_search_match_count()
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_conversation_search_match_rect(
    handle: *mut WincEmbed,
    match_index: u64,
) -> WincRect {
    let Some(embed) = (unsafe { handle.as_mut() }) else {
        return WincRect::default();
    };
    embed
        .conversation_search_match_rect(match_index)
        .map_or_else(WincRect::default, |r| WincRect {
            x: r.x,
            y: r.y,
            w: r.w,
            h: r.h,
        })
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_conversation_active_turn_index(
    handle: *const WincEmbed,
    probe_y: f32,
) -> i64 {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return -1;
    };
    embed.conversation_active_turn_index(probe_y)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_conversation_turn_y(
    handle: *const WincEmbed,
    turn_id_utf8: *const c_char,
) -> f32 {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return -1.0;
    };
    let Some(turn_id) = str_from_c(turn_id_utf8) else {
        return -1.0;
    };
    embed.conversation_turn_top_y(turn_id)
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_conversation_turn_prompt_rect(
    handle: *const WincEmbed,
    turn_id_utf8: *const c_char,
) -> WincRect {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return WincRect::default();
    };
    let Some(turn_id) = str_from_c(turn_id_utf8) else {
        return WincRect::default();
    };
    embed
        .conversation_turn_prompt_rect(turn_id)
        .map(|r| WincRect {
            x: r.x,
            y: r.y,
            w: r.w,
            h: r.h,
        })
        .unwrap_or_default()
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_status(handle: *const WincEmbed) -> WincStatus {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return WincStatus {
            mode: WincViewMode::Empty,
            is_large_file: false,
            is_dirty: false,
            is_read_only: true,
            can_save: false,
            in_conflict: false,
            deleted_on_disk: false,
            has_selection: false,
            has_preedit: false,
            diff_is_identical: false,
            fell_back_from_diff_too_large: false,
            line_count: 0,
            cursor_line: 1,
            cursor_col: 1,
            additions: 0,
            deletions: 0,
            hunk_count: 0,
            current_hunk_index: -1,
            search_matches: 0,
            search_current: -1,
            search_truncated: false,
            search_has_error: false,
            preview_kind: WincPreviewKind::None,
            preview_mode: WincPreviewMode::Source,
            can_preview: false,
            can_edit_source: false,
            cursor_kind: WincCursorKind::Arrow,
            preview_zoom: 1.0,
            media_width: 0,
            media_height: 0,
            page_count: 0,
            current_page: 0,
            sheet_count: 0,
            active_sheet: 0,
            cursor_count: 0,
            word_wrap: false,
            sticky_scroll: false,
            minimap: false,
            has_folds: false,
            blame_gutter_visible: false,
            inline_blame_visible: false,
            has_blame_data: false,
        };
    };
    embed.status()
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_caret_rect(handle: *const WincEmbed) -> WincRect {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return WincRect::default();
    };
    embed.caret_rect.map_or_else(WincRect::default, |r| WincRect {
        x: r.x,
        y: r.y,
        w: r.w,
        h: r.h,
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_copy_language_name(handle: *const WincEmbed) -> *mut c_char {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return std::ptr::null_mut();
    };
    cstring_into_raw(embed.language_name())
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_copy_encoding_name(handle: *const WincEmbed) -> *mut c_char {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return std::ptr::null_mut();
    };
    cstring_into_raw(embed.encoding_name())
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_copy_line_ending_name(handle: *const WincEmbed) -> *mut c_char {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return std::ptr::null_mut();
    };
    cstring_into_raw(embed.line_ending_name())
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_copy_last_error(handle: *const WincEmbed) -> *mut c_char {
    let Some(embed) = (unsafe { handle.as_ref() }) else {
        return std::ptr::null_mut();
    };
    embed
        .last_error
        .as_deref()
        .map(cstring_into_raw)
        .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "C" fn winc_embed_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        // SAFETY: `ptr` was allocated by `CString::into_raw` inside this crate.
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::io::Write;

    fn temp_file(name: &str) -> PathBuf {
        std::env::temp_dir().join(format!("winc-embed-test-{}-{name}", std::process::id()))
    }

    #[test]
    fn editable_diff_updates_hunks_and_saves_to_disk() {
        let path = temp_file("diff.rs");
        std::fs::write(&path, "fn main() {\n    let x = 1;\n}\n").unwrap();

        let mut embed = WincEmbed::new(900.0, 600.0, 2.0, true, 12.0).unwrap();
        let old = b"fn main() {\n    let x = 0;\n}\n";
        assert!(embed.open_diff(
            Some(old),
            false,
            Some(&path),
            None,
            false,
            "diff.rs",
            DiffLayout::SideBySide,
        ));
        let st = embed.status();
        assert_eq!(st.mode, WincViewMode::DiffSideBySide);
        assert_eq!(st.hunk_count, 1);
        assert_eq!(st.additions, 1);
        assert_eq!(st.deletions, 1);
        assert!(!st.is_dirty);
        assert!(st.can_save);

        // Render both layouts and verify non-empty BGRA pixel buffer
        assert!(render_embed(&mut embed));
        let img = embed.renderer.image().unwrap();
        assert_eq!(img.width, 1800);
        assert_eq!(img.height, 1200);

        embed.set_diff_layout(DiffLayout::Inline);
        assert_eq!(embed.status().mode, WincViewMode::DiffInline);
        assert!(render_embed(&mut embed));

        // Edit right side and save back to disk
        embed.handle_insert_text("// edited\n");
        assert!(embed.status().is_dirty);
        assert_eq!(embed.status().additions, 2);
        assert!(embed.save());
        assert!(!embed.status().is_dirty);
        let saved = std::fs::read_to_string(&path).unwrap();
        assert!(saved.starts_with("// edited\nfn main()"));

        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn large_file_falls_back_from_diff_and_edits_without_oom() {
        let path = temp_file("huge.log");
        {
            let mut f = std::fs::File::create(&path).unwrap();
            let line = b"11-19 14:35:29.753 3970 3970 E AndroidRuntime: FATAL EXCEPTION: main\n";
            // Write ~18 MiB (> 16 MiB LARGE_FILE threshold)
            let count = (18 * 1024 * 1024) / line.len();
            for _ in 0..count {
                f.write_all(line).unwrap();
            }
        }

        let mut embed = WincEmbed::new(900.0, 600.0, 2.0, true, 12.0).unwrap();
        assert!(embed.open_diff(
            None,
            true,
            Some(&path),
            None,
            false,
            "huge.log",
            DiffLayout::SideBySide,
        ));
        let st = embed.status();
        assert_eq!(st.mode, WincViewMode::File);
        assert!(st.is_large_file);
        assert!(st.fell_back_from_diff_too_large);
        assert!(st.line_count > 200_000);
        assert!(render_embed(&mut embed));

        // Edit and undo on the LargeText Piece Table
        embed.handle_insert_text("TOP\n");
        assert!(embed.status().is_dirty);
        embed.handle_command(WincCommand::Undo, false, false);
        assert!(!embed.status().is_dirty);

        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn copy_all_text_and_replace_all_text_roundtrip_and_undo() {
        let path = temp_file("sample.json");
        std::fs::write(&path, "{\"b\":2,\"a\":1}").unwrap();

        let mut embed = WincEmbed::new(800.0, 600.0, 2.0, true, 12.0).unwrap();
        assert!(embed.open_file(&path, false));
        let ptr = &mut embed as *mut WincEmbed;

        // Refuses when max_bytes is smaller than document size
        assert!(winc_embed_copy_all_text(ptr, 4).is_null());

        // Copies full text when within limit
        let copied_ptr = winc_embed_copy_all_text(ptr, 1024);
        assert!(!copied_ptr.is_null());
        let copied = unsafe { CStr::from_ptr(copied_ptr) }.to_str().unwrap().to_owned();
        winc_embed_string_free(copied_ptr);
        assert_eq!(copied, "{\"b\":2,\"a\":1}");

        // Replaces full document in one undoable transaction
        let formatted = CString::new("{\n  \"a\" : 1,\n  \"b\" : 2\n}\n").unwrap();
        assert!(winc_embed_replace_all_text(ptr, formatted.as_ptr()));
        assert!(embed.status().is_dirty);

        let after_ptr = winc_embed_copy_all_text(ptr, 1024);
        assert!(!after_ptr.is_null());
        let after = unsafe { CStr::from_ptr(after_ptr) }.to_str().unwrap().to_owned();
        winc_embed_string_free(after_ptr);
        assert_eq!(after, "{\n  \"a\" : 1,\n  \"b\" : 2\n}\n");

        // Undo reverts to original clean state
        embed.handle_command(WincCommand::Undo, false, false);
        assert!(!embed.status().is_dirty);

        // Redo + Save persists formatted text to disk
        embed.handle_command(WincCommand::Redo, false, false);
        assert!(embed.save());
        assert!(!embed.status().is_dirty);
        assert_eq!(
            std::fs::read_to_string(&path).unwrap(),
            "{\n  \"a\" : 1,\n  \"b\" : 2\n}\n"
        );

        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn markdown_svg_and_csv_native_previews_render_in_all_modes() {
        let md_path = temp_file("guide.md");
        std::fs::write(
            &md_path,
            "# Heading\n\n> Quote with `inline` code\n\n- [ ] Task one\n- [x] Task two\n\n```rust\nfn main() {}\n```\n\n| A | B |\n|---|---|\n| 1 | 2 |\n",
        )
        .unwrap();

        let mut embed = WincEmbed::new(960.0, 640.0, 2.0, true, 13.0).unwrap();
        assert!(embed.open_file(&md_path, false));
        let st = embed.status();
        assert_eq!(st.preview_kind, WincPreviewKind::Markdown);
        assert_eq!(st.preview_mode, WincPreviewMode::Preview);
        assert!(st.can_preview);
        assert!(st.can_edit_source);
        assert!(render_embed(&mut embed));

        embed.set_preview_mode(WincPreviewMode::Split);
        assert_eq!(embed.status().preview_mode, WincPreviewMode::Split);
        assert!(render_embed(&mut embed));

        embed.set_preview_mode(WincPreviewMode::Source);
        assert_eq!(embed.status().preview_mode, WincPreviewMode::Source);
        assert!(render_embed(&mut embed));

        let svg_path = temp_file("icon.svg");
        std::fs::write(
            &svg_path,
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"64\" height=\"64\"><rect width=\"64\" height=\"64\" fill=\"#78AEF2\"/></svg>",
        )
        .unwrap();
        assert!(embed.open_file(&svg_path, false));
        assert_eq!(embed.status().preview_kind, WincPreviewKind::Svg);
        assert_eq!(embed.status().media_width, 64);
        assert_eq!(embed.status().media_height, 64);
        assert!(render_embed(&mut embed));

        let csv_path = temp_file("data.csv");
        std::fs::write(&csv_path, "name,score\nAlice,95\nBob,88\n").unwrap();
        assert!(embed.open_file(&csv_path, false));
        assert_eq!(embed.status().preview_kind, WincPreviewKind::Table);
        assert_eq!(embed.status().sheet_count, 1);
        assert!(render_embed(&mut embed));

        let _ = std::fs::remove_file(&md_path);
        let _ = std::fs::remove_file(&svg_path);
        let _ = std::fs::remove_file(&csv_path);
    }

    #[test]
    fn failed_open_clears_previous_content_instead_of_leaving_stale_file() {
        let html_path = temp_file("prev.html");
        std::fs::write(&html_path, "<!DOCTYPE html><html></html>\n").unwrap();
        let bin_path = temp_file("payload.bin");
        std::fs::write(&bin_path, [0x89u8, 0x50, 0x4E, 0x47, 0x00, 0x00, 0xFF, 0x01]).unwrap();

        let mut embed = WincEmbed::new(960.0, 640.0, 2.0, true, 13.0).unwrap();
        assert!(embed.open_file(&html_path, false));
        assert_eq!(embed.status().mode, WincViewMode::File);

        assert!(!embed.open_diff(
            Some(&[0x89, 0x50, 0x4E, 0x47, 0x00, 0x00]),
            false,
            Some(&bin_path),
            None,
            false,
            "payload.bin",
            DiffLayout::SideBySide,
        ));
        assert_eq!(embed.status().mode, WincViewMode::Empty);
        assert!(embed.last_error.is_some());

        let _ = std::fs::remove_file(&html_path);
        let _ = std::fs::remove_file(&bin_path);
    }

    #[test]
    fn horizontal_scroll_clamps_to_content_in_file_and_diff_modes() {
        let short_path = temp_file("short.swift");
        std::fs::write(&short_path, "let a = 1\nlet b = 2\n").unwrap();

        let mut embed = WincEmbed::new(900.0, 600.0, 2.0, true, 13.0).unwrap();
        assert!(embed.open_file(&short_path, false));
        assert!(render_embed(&mut embed));

        // Short lines fit inside viewport -> horizontal scroll stays at 0 even with huge dx.
        embed.handle_scroll(10_000.0, 0.0);
        if let ContentMode::File { doc, .. } = &embed.content {
            assert_eq!(doc.scroll_x, 0.0);
        } else {
            panic!("expected File mode");
        }

        // Long line allows bounded horizontal scrolling and never grows infinitely.
        let long_path = temp_file("long.swift");
        let long_line = format!("let value = \"{}\"\n", "x".repeat(240));
        std::fs::write(&long_path, &long_line).unwrap();
        assert!(embed.open_file(&long_path, false));
        assert!(render_embed(&mut embed));

        embed.handle_scroll(50_000.0, 0.0);
        let clamped_file_x = match &embed.content {
            ContentMode::File { doc, .. } => doc.scroll_x,
            _ => panic!("expected File mode"),
        };
        assert!(clamped_file_x > 100.0 && clamped_file_x < 5_000.0);

        // Further scrolling right must not increase scroll_x past its bound.
        embed.handle_scroll(50_000.0, 0.0);
        if let ContentMode::File { doc, .. } = &embed.content {
            assert_eq!(doc.scroll_x, clamped_file_x);
        }

        // Widening the viewport clamps scroll_x back down.
        embed.resize(3_000.0, 600.0, 2.0);
        if let ContentMode::File { doc, .. } = &embed.content {
            assert_eq!(doc.scroll_x, 0.0);
        }

        // Side-by-side and inline diff modes must also clamp horizontal scroll cleanly.
        embed.resize(900.0, 600.0, 2.0);
        let short_old = b"fn demo() {\n    let x = 1;\n}\n";
        let short_new = b"fn demo() {\n    let x = 2;\n}\n";
        assert!(embed.open_diff(
            Some(short_old),
            false,
            None,
            Some(short_new),
            false,
            "demo.rs",
            DiffLayout::SideBySide,
        ));
        assert!(render_embed(&mut embed));
        embed.handle_scroll(20_000.0, 0.0);
        if let ContentMode::Diff { scroll_x, .. } = &embed.content {
            assert_eq!(*scroll_x, 0.0);
        }

        let long_old = format!("let a = \"{}\";\n", "a".repeat(200));
        let long_new = format!("let a = \"{}\";\n", "b".repeat(200));
        assert!(embed.open_diff(
            Some(long_old.as_bytes()),
            false,
            None,
            Some(long_new.as_bytes()),
            false,
            "long.rs",
            DiffLayout::SideBySide,
        ));
        assert!(render_embed(&mut embed));
        embed.handle_scroll(50_000.0, 0.0);
        let sbs_max = match &embed.content {
            ContentMode::Diff { scroll_x, .. } => *scroll_x,
            _ => panic!("expected Diff mode"),
        };
        assert!(sbs_max > 100.0 && sbs_max < 5_000.0);
        embed.handle_scroll(50_000.0, 0.0);
        if let ContentMode::Diff { scroll_x, .. } = &embed.content {
            assert_eq!(*scroll_x, sbs_max);
        }

        // Switching to wider Inline layout clamps scroll_x smoothly to the new smaller max.
        embed.set_diff_layout(DiffLayout::Inline);
        let inline_after = match &embed.content {
            ContentMode::Diff { scroll_x, .. } => *scroll_x,
            _ => panic!("expected Diff mode"),
        };
        assert!(inline_after < sbs_max);
        embed.handle_scroll(50_000.0, 0.0);
        if let ContentMode::Diff { scroll_x, .. } = &embed.content {
            assert_eq!(*scroll_x, inline_after);
        }

        let _ = std::fs::remove_file(&short_path);
        let _ = std::fs::remove_file(&long_path);
    }

    #[test]
    fn inline_markdown_search_respects_options_and_reports_match_rects() {
        let mut embed = WincEmbed::new(640.0, 480.0, 2.0, true, 13.5).unwrap();
        let md = "# Heading\n\nAlpha beta **alpha** alphabet.\n\nSecond paragraph with [alpha](https://hidden.example.com/alpha) link.\n";
        assert!(embed.open_markdown_text(md, None, true, None));
        let height = embed.markdown_content_height(600.0);
        assert!(height > 20.0);

        // Case-insensitive substring matches rendered text only (not the hidden URL).
        embed.set_search("alpha", false, false, false);
        assert_eq!(embed.markdown_active_search_match, None);
        assert_eq!(embed.markdown_match_count(), 4);

        // Match case only matches lowercase occurrences.
        embed.set_search("alpha", true, false, false);
        assert_eq!(embed.markdown_match_count(), 3);

        // Whole word excludes "alphabet".
        embed.set_search("alpha", false, true, false);
        assert_eq!(embed.markdown_match_count(), 3);

        // Regex search works across rendered Markdown text.
        embed.set_search("alpha(bet)?", true, false, true);
        assert_eq!(embed.markdown_match_count(), 3);

        // Markdown syntax tokens and link URLs are not matched in rendered view.
        embed.set_search("**", false, false, false);
        assert_eq!(embed.markdown_match_count(), 0);
        embed.set_search("hidden.example.com", false, false, false);
        assert_eq!(embed.markdown_match_count(), 0);

        // Match rects are monotonically non-decreasing in Y across paragraphs.
        embed.set_search("alpha", false, true, false);
        let r0 = embed.markdown_match_rect(0).expect("first match rect");
        let r2 = embed.markdown_match_rect(2).expect("third match rect");
        assert!(r0.h > 0.0 && r2.h > 0.0);
        assert!(r2.y > r0.y);

        // Active match can be selected and rendered cleanly.
        embed.set_markdown_active_match(1);
        assert!(render_embed(&mut embed));
    }

    #[test]
    fn highlight_lines_jumps_to_start_highlights_range_and_clears_on_edit() {
        let mut embed = WincEmbed::new(800.0, 400.0, 2.0, true, 13.0).unwrap();
        let path = std::env::temp_dir().join(format!(
            "winc_embed_highlight_{}.swift",
            std::process::id()
        ));
        let mut body = String::new();
        for i in 1..=260 {
            body.push_str(&format!("let line_{i} = {i}\n"));
        }
        std::fs::write(&path, &body).unwrap();
        assert!(embed.open_file(&path, false));

        embed.highlight_lines(77, 231);
        assert_eq!(embed.highlighted_lines, Some((76, 230)));
        assert_eq!(embed.status().cursor_line, 77);
        if let ContentMode::File { doc, .. } = &embed.content {
            assert!(doc.scroll_line >= 68.0 && doc.scroll_line <= 76.0);
        } else {
            panic!("expected File mode");
        }
        assert!(render_embed(&mut embed));

        // Out-of-bounds range clamps safely to the last line.
        embed.highlight_lines(999, 1200);
        assert_eq!(embed.highlighted_lines, Some((260, 260)));
        assert!(render_embed(&mut embed));

        // Editing advances doc.revision so stale highlights are not rendered.
        embed.handle_insert_text("// edit\n");
        if let ContentMode::File { doc, .. } = &embed.content {
            assert_ne!(doc.revision, embed.highlighted_revision);
        }
        assert!(render_embed(&mut embed));

        // Passing 0 clears the highlight explicitly.
        embed.highlight_lines(0, 0);
        assert_eq!(embed.highlighted_lines, None);

        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn markdown_preview_search_steps_forward_backward_focuses_and_scrolls() {
        let mut embed = WincEmbed::new(720.0, 320.0, 2.0, true, 13.5).unwrap();
        let path = std::env::temp_dir().join(format!(
            "winc_embed_md_search_preview_{}.md",
            std::process::id()
        ));
        let mut body = String::from("# macOS Top Heading\n\n");
        body.push_str("Intro paragraph mentioning [Mac](https://hidden.example.com/mac-url) once.\n\n");
        for i in 1..=22 {
            body.push_str(&format!(
                "## Section {i}\n\nFiller paragraph number {i} without the search keyword.\n\n"
            ));
        }
        body.push_str("## Bottom Section\n\nFinal macOS match near the bottom of the document.\n");
        std::fs::write(&path, &body).unwrap();

        assert!(embed.open_file_with_mode(&path, false, Some(WincPreviewMode::Preview)));
        assert!(render_embed(&mut embed));

        // Rendered preview finds only visible matches ("macOS" in title, "Mac" link text, "macOS" at bottom),
        // NOT the hidden link URL "mac-url".
        embed.set_search("mac", false, false, false);
        let st0 = embed.status();
        assert_eq!(st0.search_matches, 3);
        assert_eq!(st0.search_current, 0);
        assert!(!st0.search_has_error);
        assert_eq!(embed.markdown_active_search_match, Some(0));
        assert!(render_embed(&mut embed));

        let md_scroll = |e: &WincEmbed| -> f32 {
            match &e.content {
                ContentMode::File {
                    preview: Some(PreviewState::Markdown(md)),
                    ..
                } => md.scroll_y,
                _ => panic!("expected Markdown preview"),
            }
        };
        let scroll_at_0 = md_scroll(&embed);

        // Step forward to match 1 and match 2 (near bottom) -> preview scrolls down.
        embed.search_next(false);
        assert_eq!(embed.status().search_current, 1);
        assert_eq!(embed.markdown_active_search_match, Some(1));

        embed.search_next(false);
        assert_eq!(embed.status().search_current, 2);
        assert_eq!(embed.markdown_active_search_match, Some(2));
        let scroll_at_bottom = md_scroll(&embed);
        assert!(
            scroll_at_bottom > scroll_at_0 + 200.0,
            "expected preview to scroll down to bottom match, got {scroll_at_bottom} vs {scroll_at_0}"
        );
        assert!(render_embed(&mut embed));

        // Step backward -> moves cleanly to match 1, then match 0, scrolling back up!
        embed.search_next(true);
        assert_eq!(embed.status().search_current, 1);
        assert_eq!(embed.markdown_active_search_match, Some(1));
        let scroll_back_1 = md_scroll(&embed);
        assert!(
            scroll_back_1 < scroll_at_bottom,
            "expected backward jump to scroll back upward: {scroll_back_1} vs {scroll_at_bottom}"
        );

        embed.search_next(true);
        assert_eq!(embed.status().search_current, 0);
        assert_eq!(embed.markdown_active_search_match, Some(0));
        assert!(md_scroll(&embed) <= scroll_back_1);

        // Wrap backward from match 0 -> jumps to last match (2) and scrolls down again.
        embed.search_next(true);
        assert_eq!(embed.status().search_current, 2);
        assert_eq!(embed.markdown_active_search_match, Some(2));
        assert!(md_scroll(&embed) > scroll_at_0 + 200.0);

        // Invalid regex reports search_has_error in standalone Markdown preview mode.
        embed.set_search("[unclosed", false, false, true);
        let st_err = embed.status();
        assert!(st_err.search_has_error);
        assert_eq!(st_err.search_matches, 0);
        assert_eq!(st_err.search_current, -1);

        // Clearing query clears active focus and counts.
        embed.set_search("", false, false, false);
        let st_clear = embed.status();
        assert_eq!(st_clear.search_matches, 0);
        assert_eq!(st_clear.search_current, -1);
        assert!(!st_clear.search_has_error);
        assert_eq!(embed.markdown_active_search_match, None);

        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn source_and_split_search_step_backwards_and_sync_across_preview_modes() {
        let mut embed = WincEmbed::new(900.0, 360.0, 2.0, true, 13.0).unwrap();
        let path = std::env::temp_dir().join(format!(
            "winc_embed_md_search_split_{}.md",
            std::process::id()
        ));
        let mut body = String::from("# First Mac Heading\n\n");
        for i in 1..=18 {
            body.push_str(&format!("Paragraph {i} with plain body text.\n\n"));
        }
        body.push_str("Second Mac occurrence in the middle.\n\n");
        for i in 19..=36 {
            body.push_str(&format!("Paragraph {i} with more body text.\n\n"));
        }
        body.push_str("Third Mac occurrence at the end.\n");
        std::fs::write(&path, &body).unwrap();

        assert!(embed.open_file_with_mode(&path, false, Some(WincPreviewMode::Source)));
        assert!(render_embed(&mut embed));

        // Incremental typing stays anchored on match 0 instead of jumping ahead per keystroke.
        embed.set_search("M", false, false, false);
        assert_eq!(embed.status().search_current, 0);
        embed.set_search("Ma", false, false, false);
        assert_eq!(embed.status().search_current, 0);
        embed.set_search("Mac", false, false, false);
        assert_eq!(embed.status().search_matches, 3);
        assert_eq!(embed.status().search_current, 0);

        // Step forward 0 -> 1 -> 2, then backward 2 -> 1 -> 0 -> 2 (must never stick on current!).
        embed.search_next(false);
        assert_eq!(embed.status().search_current, 1);
        embed.search_next(false);
        assert_eq!(embed.status().search_current, 2);

        embed.search_next(true);
        assert_eq!(embed.status().search_current, 1);
        embed.search_next(true);
        assert_eq!(embed.status().search_current, 0);
        embed.search_next(true);
        assert_eq!(embed.status().search_current, 2);

        // Switch to Split mode -> right Markdown preview syncs active highlight & scroll.
        embed.set_preview_mode(WincPreviewMode::Split);
        assert_eq!(embed.markdown_active_search_match, Some(2));
        assert!(render_embed(&mut embed));

        // Stepping backwards in Split mode updates both Source and Markdown Preview focus.
        embed.search_next(true);
        assert_eq!(embed.status().search_current, 1);
        assert_eq!(embed.markdown_active_search_match, Some(1));
        assert!(render_embed(&mut embed));

        // Switching Split -> Preview preserves match 1; stepping backwards goes to 0.
        embed.set_preview_mode(WincPreviewMode::Preview);
        assert_eq!(embed.status().search_current, 1);
        assert_eq!(embed.markdown_active_search_match, Some(1));
        embed.search_next(true);
        assert_eq!(embed.status().search_current, 0);

        // Switching Preview -> Source maps back to match 0 cleanly.
        embed.set_preview_mode(WincPreviewMode::Source);
        assert_eq!(embed.status().search_current, 0);

        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn expanding_diff_fold_preserves_viewport_position_in_side_by_side_and_inline() {
        use winc_editor::diff_view::LEFT;

        // 1. Top-of-file fold (gap == 0): expanding 300 leading unchanged lines must keep
        //    the code below the fold at its exact screen row instead of jumping to line 1.
        let mut old_top = String::new();
        let mut new_top = String::new();
        for i in 1..=360 {
            let line = format!("val line_{i} = {i}\n");
            old_top.push_str(&line);
            if (310..=345).contains(&i) {
                new_top.push_str(&format!("val line_{i} = {} // changed\n", i + 1000));
            } else {
                new_top.push_str(&line);
            }
        }

        for layout in [DiffLayout::SideBySide, DiffLayout::Inline] {
            let mut embed = WincEmbed::new(960.0, 520.0, 2.0, true, 13.0).unwrap();
            assert!(embed.open_diff(
                Some(old_top.as_bytes()),
                false,
                None,
                Some(new_top.as_bytes()),
                false,
                "TopFold.kt",
                layout,
            ));
            assert!(render_embed(&mut embed));

            let lm = embed.last_metrics;
            let visible = lm.visible_rows();
            let (fold_y, below_line, below_screen_row_before) = match &mut embed.content {
                ContentMode::Diff {
                    view, scroll_line, ..
                } => {
                    *scroll_line = 0.0;
                    let fold_idx = view.rows[RIGHT]
                        .iter()
                        .position(|r| matches!(r, winc_editor::diff_view::SideRow::Fold { gap: 0, .. }))
                        .expect("expected top-of-file fold");
                    let below_line = view.line_at(RIGHT, fold_idx + 1).expect("line below top fold");
                    let top_row = match layout {
                        DiffLayout::SideBySide => view.side_scroll(RIGHT, *scroll_line, visible),
                        DiffLayout::Inline => *scroll_line,
                    };
                    let fold_screen_row = fold_idx as f64 - top_row;
                    let below_screen_row = (fold_idx + 1) as f64 - top_row;
                    let click_y = ((fold_screen_row + 0.5) as f32) * lm.line_height;
                    (click_y, below_line, below_screen_row)
                }
                _ => panic!("expected Diff mode"),
            };

            let click_x = if layout == DiffLayout::SideBySide {
                embed.width * 0.75
            } else {
                120.0
            };
            embed.handle_mouse_down(click_x, fold_y, 1, false);
            embed.handle_mouse_up();

            match &embed.content {
                ContentMode::Diff {
                    view, scroll_line, ..
                } => {
                    assert!(
                        *scroll_line > 200.0,
                        "layout={layout:?}: expanding gap 0 must not leave viewport at file start (scroll_line={scroll_line})"
                    );
                    let new_below_row = view.row_of(RIGHT, below_line) as f64;
                    let below_screen_row_after = match layout {
                        DiffLayout::SideBySide => {
                            new_below_row - view.side_scroll(RIGHT, *scroll_line, visible)
                        }
                        DiffLayout::Inline => view.pos_of(RIGHT, new_below_row) - *scroll_line,
                    };
                    assert!(
                        (below_screen_row_after - below_screen_row_before).abs() < 0.05,
                        "layout={layout:?}: line below top fold shifted from {below_screen_row_before} to {below_screen_row_after}"
                    );
                }
                _ => panic!("expected Diff mode"),
            }
        }

        // 2. Middle fold (gap == 1, 300 unchanged lines between hunk near line 13 and hunk at line 321):
        //    - When the fold is in the upper half of the viewport, expanding keeps the lower code fixed.
        //    - When the fold is in the lower half of the viewport, expanding keeps the upper code fixed.
        let mut old_mid = String::new();
        let mut new_mid = String::new();
        for i in 1..=380 {
            let line = format!("val item_{i} = {i}\n");
            old_mid.push_str(&line);
            if i == 13 {
                new_mid.push_str("import added.line.Thirteen\n");
                new_mid.push_str(&line);
            } else if i == 321 {
                new_mid.push_str("fun resolveHlsSource(\n");
                new_mid.push_str("    model: NLEModel,\n");
                new_mid.push_str("    currentSource: EditVideoSource,\n");
                new_mid.push_str("): HlsTimelineSource? {\n");
            } else {
                new_mid.push_str(&line);
            }
        }

        for layout in [DiffLayout::SideBySide, DiffLayout::Inline] {
            // 2a. Upper-half fold click -> code below fold stays pinned at its screen row.
            let mut embed = WincEmbed::new(960.0, 560.0, 2.0, true, 13.0).unwrap();
            assert!(embed.open_diff(
                Some(old_mid.as_bytes()),
                false,
                None,
                Some(new_mid.as_bytes()),
                false,
                "MiddleFold.kt",
                layout,
            ));
            assert!(render_embed(&mut embed));

            let lm = embed.last_metrics;
            let visible = lm.visible_rows();
            let (click_x, click_y, below_line, below_screen_before) = match &mut embed.content {
                ContentMode::Diff {
                    view, scroll_line, ..
                } => {
                    let fold_row_left = view.rows[LEFT]
                        .iter()
                        .position(|r| matches!(r, winc_editor::diff_view::SideRow::Fold { gap: 1, .. }))
                        .expect("expected middle fold on left");
                    let fold_row_right = view.rows[RIGHT]
                        .iter()
                        .position(|r| matches!(r, winc_editor::diff_view::SideRow::Fold { gap: 1, .. }))
                        .expect("expected middle fold on right");
                    // Position the fold at ~6 rows from the top (upper half, matching the bug report).
                    let target_fold_screen = 6.0;
                    *scroll_line = match layout {
                        DiffLayout::SideBySide => view.pos_of_top(
                            LEFT,
                            (fold_row_left as f64 - target_fold_screen).max(0.0),
                            visible,
                        ),
                        DiffLayout::Inline => {
                            (view.pos_of(RIGHT, fold_row_right as f64) - target_fold_screen).max(0.0)
                        }
                    };
                    let (side, fold_row, top_row, click_x) = match layout {
                        DiffLayout::SideBySide => (
                            LEFT,
                            fold_row_left,
                            view.side_scroll(LEFT, *scroll_line, visible),
                            160.0,
                        ),
                        DiffLayout::Inline => (
                            RIGHT,
                            fold_row_right,
                            *scroll_line,
                            160.0,
                        ),
                    };
                    let fold_screen = match layout {
                        DiffLayout::SideBySide => fold_row as f64 - top_row,
                        DiffLayout::Inline => view.pos_of(RIGHT, fold_row as f64) - top_row,
                    };
                    assert!(fold_screen < visible * 0.5);
                    let below_line = view.line_at(side, fold_row + 1).expect("line below middle fold");
                    let below_screen = fold_screen + 1.0;
                    let click_y = ((fold_screen + 0.5) as f32) * lm.line_height;
                    (click_x, click_y, below_line, below_screen)
                }
                _ => panic!("expected Diff mode"),
            };

            embed.handle_mouse_down(click_x, click_y, 1, false);
            embed.handle_mouse_up();

            match &embed.content {
                ContentMode::Diff {
                    view, scroll_line, ..
                } => {
                    let side = if layout == DiffLayout::SideBySide { LEFT } else { RIGHT };
                    let new_below_row = view.row_of(side, below_line) as f64;
                    let below_screen_after = match layout {
                        DiffLayout::SideBySide => {
                            new_below_row - view.side_scroll(side, *scroll_line, visible)
                        }
                        DiffLayout::Inline => view.pos_of(side, new_below_row) - *scroll_line,
                    };
                    assert!(
                        (below_screen_after - below_screen_before).abs() < 0.05,
                        "layout={layout:?}: upper-half middle fold moved lower line from {below_screen_before} to {below_screen_after}"
                    );
                }
                _ => panic!("expected Diff mode"),
            }

            // 2b. Bottom-of-file fold (gap == hunks.len()): expanding must keep code above fixed
            //     and never jump to EOF.
            let mut embed_bot = WincEmbed::new(960.0, 560.0, 2.0, true, 13.0).unwrap();
            assert!(embed_bot.open_diff(
                Some(old_mid.as_bytes()),
                false,
                None,
                Some(new_mid.as_bytes()),
                false,
                "BottomFold.kt",
                layout,
            ));
            assert!(render_embed(&mut embed_bot));

            let lm = embed_bot.last_metrics;
            let visible = lm.visible_rows();
            let (click_y, above_line, above_screen_before) = match &mut embed_bot.content {
                ContentMode::Diff {
                    view, scroll_line, ..
                } => {
                    let last_gap = view.hunks.len();
                    let fold_row = view.rows[RIGHT]
                        .iter()
                        .position(|r| matches!(r, winc_editor::diff_view::SideRow::Fold { gap, .. } if *gap == last_gap))
                        .expect("expected bottom-of-file fold");
                    // Place the bottom fold in the upper half (row 8) to verify bottom-of-file
                    // always anchors above rather than jumping to EOF.
                    *scroll_line = match layout {
                        DiffLayout::SideBySide => {
                            view.pos_of_top(RIGHT, (fold_row as f64 - 8.0).max(0.0), visible)
                        }
                        DiffLayout::Inline => {
                            (view.pos_of(RIGHT, fold_row as f64) - 8.0).max(0.0)
                        }
                    };
                    let fold_screen = match layout {
                        DiffLayout::SideBySide => {
                            fold_row as f64 - view.side_scroll(RIGHT, *scroll_line, visible)
                        }
                        DiffLayout::Inline => view.pos_of(RIGHT, fold_row as f64) - *scroll_line,
                    };
                    let above_line = view.line_at(RIGHT, fold_row - 1).expect("line above bottom fold");
                    let above_screen = fold_screen - 1.0;
                    let click_y = ((fold_screen + 0.5) as f32) * lm.line_height;
                    (click_y, above_line, above_screen)
                }
                _ => panic!("expected Diff mode"),
            };

            let click_x = if layout == DiffLayout::SideBySide {
                embed_bot.width * 0.75
            } else {
                160.0
            };
            embed_bot.handle_mouse_down(click_x, click_y, 1, false);
            embed_bot.handle_mouse_up();

            match &embed_bot.content {
                ContentMode::Diff {
                    view, scroll_line, ..
                } => {
                    let new_above_row = view.row_of(RIGHT, above_line) as f64;
                    let above_screen_after = match layout {
                        DiffLayout::SideBySide => {
                            new_above_row - view.side_scroll(RIGHT, *scroll_line, visible)
                        }
                        DiffLayout::Inline => view.pos_of(RIGHT, new_above_row) - *scroll_line,
                    };
                    assert!(
                        (above_screen_after - above_screen_before).abs() < 0.05,
                        "layout={layout:?}: bottom fold moved upper line from {above_screen_before} to {above_screen_after}"
                    );
                }
                _ => panic!("expected Diff mode"),
            }

            // 2c. Lower-half middle fold click -> code above fold stays pinned at its screen row.
            let mut old_low = String::new();
            let mut new_low = String::new();
            for i in 1..=380 {
                let line = format!("val item_{i} = {i}\n");
                old_low.push_str(&line);
                if (1..=25).contains(&i) {
                    new_low.push_str(&format!("val changed_{i} = {i}\n"));
                } else if i == 330 {
                    new_low.push_str("val changed_330 = 999\n");
                } else {
                    new_low.push_str(&line);
                }
            }

            let mut embed_low = WincEmbed::new(960.0, 560.0, 2.0, true, 13.0).unwrap();
            assert!(embed_low.open_diff(
                Some(old_low.as_bytes()),
                false,
                None,
                Some(new_low.as_bytes()),
                false,
                "LowerHalfFold.kt",
                layout,
            ));
            assert!(render_embed(&mut embed_low));

            let lm = embed_low.last_metrics;
            let visible = lm.visible_rows();
            let (click_y, above_line, above_screen_before) = match &mut embed_low.content {
                ContentMode::Diff {
                    view, scroll_line, ..
                } => {
                    let fold_row = view.rows[RIGHT]
                        .iter()
                        .position(|r| matches!(r, winc_editor::diff_view::SideRow::Fold { gap: 1, .. }))
                        .expect("expected middle fold in lower-half test");
                    let target_fold_screen = (visible * 0.75).floor();
                    *scroll_line = match layout {
                        DiffLayout::SideBySide => view.pos_of_top(
                            RIGHT,
                            (fold_row as f64 - target_fold_screen).max(0.0),
                            visible,
                        ),
                        DiffLayout::Inline => {
                            (view.pos_of(RIGHT, fold_row as f64) - target_fold_screen).max(0.0)
                        }
                    };
                    let fold_screen = match layout {
                        DiffLayout::SideBySide => {
                            fold_row as f64 - view.side_scroll(RIGHT, *scroll_line, visible)
                        }
                        DiffLayout::Inline => view.pos_of(RIGHT, fold_row as f64) - *scroll_line,
                    };
                    assert!(fold_screen >= visible * 0.5);
                    let above_line = view.line_at(RIGHT, fold_row - 1).expect("line above lower-half fold");
                    let above_screen = fold_screen - 1.0;
                    let click_y = ((fold_screen + 0.5) as f32) * lm.line_height;
                    (click_y, above_line, above_screen)
                }
                _ => panic!("expected Diff mode"),
            };

            let click_x = if layout == DiffLayout::SideBySide {
                embed_low.width * 0.75
            } else {
                160.0
            };
            embed_low.handle_mouse_down(click_x, click_y, 1, false);
            embed_low.handle_mouse_up();

            match &embed_low.content {
                ContentMode::Diff {
                    view, scroll_line, ..
                } => {
                    let new_above_row = view.row_of(RIGHT, above_line) as f64;
                    let above_screen_after = match layout {
                        DiffLayout::SideBySide => {
                            new_above_row - view.side_scroll(RIGHT, *scroll_line, visible)
                        }
                        DiffLayout::Inline => view.pos_of(RIGHT, new_above_row) - *scroll_line,
                    };
                    assert!(
                        (above_screen_after - above_screen_before).abs() < 0.05,
                        "layout={layout:?}: lower-half middle fold moved upper line from {above_screen_before} to {above_screen_after}"
                    );
                }
                _ => panic!("expected Diff mode"),
            }
        }
    }

    #[test]
    fn disk_sync_reloads_clean_files_detects_conflicts_and_supports_undoable_take_disk() {
        let dir = std::env::temp_dir().join(format!(
            "winc-embed-disk-sync-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let path = dir.join("notes.md");
        std::fs::write(&path, "# Title\ninitial body\n").unwrap();

        let mut embed = WincEmbed::new(900.0, 600.0, 2.0, true, 13.0).unwrap();
        assert!(embed.open_file(&path, false));
        assert_eq!(embed.sync_with_disk(), WincDiskSyncResult::Unchanged);
        assert!(!embed.status().in_conflict);
        assert!(!embed.status().deleted_on_disk);

        let read_all = |e: &WincEmbed| -> String {
            let ptr = winc_embed_copy_all_text(e as *const WincEmbed, 4096);
            assert!(!ptr.is_null());
            let text = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_owned();
            winc_embed_string_free(ptr);
            text
        };

        // 1. Clean file modified externally -> auto-reloads seamlessly.
        std::fs::write(&path, "# Title\nupdated externally from disk\n").unwrap();
        assert_eq!(embed.sync_with_disk(), WincDiskSyncResult::Reloaded);
        assert!(!embed.status().is_dirty);
        assert!(!embed.status().in_conflict);
        assert!(read_all(&embed).contains("updated externally from disk"));

        // 2. Dirty file modified externally -> enters conflict without losing local edits.
        embed.set_preview_mode(WincPreviewMode::Source);
        embed.handle_insert_text("LOCAL ");
        assert!(embed.status().is_dirty);
        std::fs::write(&path, "# Title\nexternal edit v2 with longer content\n").unwrap();
        assert_eq!(embed.sync_with_disk(), WincDiskSyncResult::Conflict);
        assert!(embed.status().in_conflict);
        assert!(read_all(&embed).starts_with("LOCAL "));
        assert_eq!(
            embed.copy_disk_text().as_deref(),
            Some("# Title\nexternal edit v2 with longer content\n")
        );

        // 3. Taking disk version resolves conflict and remains undoable via Undo (`⌘Z`).
        assert!(embed.take_disk_version());
        assert!(!embed.status().in_conflict);
        assert!(!embed.status().is_dirty);
        assert!(read_all(&embed).contains("external edit v2"));
        embed.handle_command(WincCommand::Undo, false, false);
        assert!(embed.status().is_dirty);
        assert!(read_all(&embed).starts_with("LOCAL "));

        // 4. Silent external change before save -> check_overwrite catches it, keep_mine allows save.
        std::fs::write(&path, "# Title\nexternal edit v3 even longer than before\n").unwrap();
        assert!(embed.check_overwrite());
        assert!(embed.status().in_conflict);
        embed.keep_mine();
        assert!(!embed.status().in_conflict);
        assert!(embed.save());
        assert!(std::fs::read_to_string(&path).unwrap().starts_with("LOCAL "));

        // 5. File removed from disk -> reports Deleted; saving recreates it.
        std::fs::remove_file(&path).unwrap();
        assert_eq!(embed.sync_with_disk(), WincDiskSyncResult::Deleted);
        assert!(embed.status().deleted_on_disk);
        assert!(embed.save());
        assert!(!embed.status().deleted_on_disk);
        assert!(path.exists());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn migrated_editor_features_replace_wrap_fold_multicursor_symbols_encoding_and_views() {
        let dir = std::env::temp_dir().join(format!(
            "winc-embed-features-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let path = dir.join("sample.rs");
        let source = [
            "struct Alpha {",
            "    value: i32,",
            "}",
            "",
            "fn helper(foo: i32) -> i32 {",
            "    let foo = foo + 1;",
            "    // see https://example.com/docs",
            "    foo",
            "}",
            "",
        ]
        .join("\n");
        std::fs::write(&path, &source).unwrap();

        let mut embed = WincEmbed::new(900.0, 520.0, 2.0, true, 13.0).unwrap();
        assert!(embed.open_file(&path, false));
        assert!(render_embed(&mut embed));

        let read_all = |e: &WincEmbed| -> String {
            let ptr = winc_embed_copy_all_text(e as *const WincEmbed, 16 * 1024);
            assert!(!ptr.is_null());
            let text = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_owned();
            winc_embed_string_free(ptr);
            text
        };

        // 1. Symbols / Outline JSON
        let syms = embed.copy_symbols_json().expect("symbols json");
        assert!(syms.contains("\"name\":\"Alpha\""));
        assert!(syms.contains("\"name\":\"helper\""));

        // 2. Go to line & column + Jump to matching bracket
        embed.goto_line(5, 28); // at `{` on `fn helper(...) -> i32 {`
        assert_eq!(embed.status().cursor_line, 5);
        embed.handle_command(WincCommand::JumpToBracket, false, false);
        assert_eq!(embed.status().cursor_line, 9);

        // 3. Code Folding + Render
        embed.goto_line(6, 5);
        embed.handle_command(WincCommand::Fold, false, false);
        assert!(embed.status().has_folds);
        assert!(render_embed(&mut embed));
        embed.handle_command(WincCommand::UnfoldAll, false, false);
        assert!(!embed.status().has_folds);

        // 4. Word Wrap + Sticky Scroll + Minimap rendering
        embed.set_word_wrap(true);
        embed.set_sticky_scroll(true);
        embed.set_minimap(true);
        assert!(embed.status().word_wrap);
        assert!(embed.status().sticky_scroll);
        assert!(embed.status().minimap);
        assert!(render_embed(&mut embed));

        // 5. Multi-cursor (`AddNextOccurrence` + edit + `CollapseCursors`)
        embed.goto_line(6, 9); // on `foo`
        embed.handle_command(WincCommand::AddNextOccurrence, false, false);
        embed.handle_command(WincCommand::AddNextOccurrence, false, false);
        assert!(embed.status().cursor_count >= 2);
        assert!(render_embed(&mut embed));
        embed.handle_command(WincCommand::CollapseCursors, false, false);
        assert_eq!(embed.status().cursor_count, 1);

        // 6. Find & Replace (current + all)
        embed.set_search("foo", true, true, false);
        assert!(embed.status().search_matches >= 3);
        let replaced = embed.replace_all("bar");
        assert!(replaced >= 3);
        assert!(read_all(&embed).contains("let bar = bar + 1;"));

        // 7. Line editing (MoveLineDown + CaseUpper)
        embed.goto_line(1, 1);
        embed.handle_command(WincCommand::MoveLineDown, false, false);
        assert!(read_all(&embed).starts_with("    value: i32,\nstruct Alpha {"));

        // 8. Line ending conversion + Save encoding
        assert!(embed.set_line_ending(true));
        assert_eq!(embed.line_ending_name(), "CRLF");
        assert!(embed.set_save_encoding("UTF-8 BOM"));
        assert_eq!(embed.encoding_name(), "UTF-8 BOM");
        assert!(embed.save());
        assert!(embed.reopen_with_encoding("UTF-8 BOM"));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn markdown_preview_and_readonly_diff_report_accurate_cursor_line() {
        // 1. Markdown preview mode: clicking on a later block reports its source line (> 1).
        let dir = std::env::temp_dir().join(format!(
            "winc-embed-cursor-line-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let md_path = dir.join("plan.md");
        let md_content = [
            "# Implementation Plan",
            "",
            "First paragraph intro.",
            "",
            "## Section Two",
            "",
            "- Item alpha",
            "- Target phrase on line eight",
            "- Item gamma",
            "",
        ]
        .join("\n");
        std::fs::write(&md_path, &md_content).unwrap();

        let mut embed = WincEmbed::new(900.0, 600.0, 2.0, true, 13.0).unwrap();
        assert!(embed.open_file(&md_path, false));
        assert_eq!(embed.status().preview_mode, WincPreviewMode::Preview);
        assert!(render_embed(&mut embed));

        // Click near the bottom of the rendered content (around line 8).
        embed.handle_mouse_down(120.0, 220.0, 1, false);
        embed.handle_mouse_up();
        let md_line = embed.status().cursor_line;
        assert!(
            md_line > 1,
            "Markdown preview click should report source line > 1, got {md_line}"
        );

        let _ = std::fs::remove_dir_all(&dir);

        // 2. Read-only in-memory diff: clicking a later line updates cursor_line and copy_all_text works.
        let old_lines: Vec<String> = (1..=30).map(|i| format!("line {i} original")).collect();
        let mut new_lines = old_lines.clone();
        new_lines[14] = "line 15 modified by agent".to_owned();
        let old_str = old_lines.join("\n");
        let new_str = new_lines.join("\n");

        assert!(embed.open_diff(
            Some(old_str.as_bytes()),
            false,
            None,
            Some(new_str.as_bytes()),
            false,
            "Sample.swift",
            DiffLayout::SideBySide,
        ));
        assert!(render_embed(&mut embed));
        // Click into the right side of the diff around row 6 on screen (near hunk line 15).
        embed.handle_mouse_down(650.0, 110.0, 1, false);
        embed.handle_mouse_up();
        let diff_line = embed.status().cursor_line;
        assert!(
            diff_line > 1,
            "Read-only diff click should report cursor_line > 1, got {diff_line}"
        );

        let all_ptr = winc_embed_copy_all_text(&embed as *const WincEmbed, 64 * 1024);
        assert!(!all_ptr.is_null(), "Read-only diff should expose text via copy_all_text");
        let all_text = unsafe { CStr::from_ptr(all_ptr) }.to_str().unwrap().to_owned();
        winc_embed_string_free(all_ptr);
        assert!(all_text.contains("line 15 modified by agent"));
    }

    #[test]
    fn git_blame_wire_roundtrip_renders_gutter_inline_and_emits_commit_click() {
        let dir = std::env::temp_dir().join(format!(
            "winc-embed-blame-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let path = dir.join("blame_demo.rs");
        std::fs::write(&path, "fn alpha() {}\nfn beta() {}\nfn gamma() {}\n").unwrap();

        let blame = Blame {
            commits: vec![
                BlameCommit {
                    oid: "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678".to_owned(),
                    author: "Alice".to_owned(),
                    time: 1_750_000_000,
                    offset: 0,
                    summary: "feat: add alpha and beta".to_owned(),
                    uncommitted: false,
                },
                BlameCommit {
                    oid: "0000000000000000000000000000000000000000".to_owned(),
                    author: "Not Committed Yet".to_owned(),
                    time: 0,
                    offset: 0,
                    summary: String::new(),
                    uncommitted: true,
                },
            ],
            lines: vec![0, 0, 1],
        };
        let wire = encode_blame_wire(&blame);
        let decoded = decode_blame_wire(&wire).expect("decoded blame");
        assert_eq!(decoded.commits.len(), 2);
        assert_eq!(decoded.lines, vec![0, 0, 1]);
        assert_eq!(decoded.commits[0].author, "Alice");
        assert!(decoded.commits[1].uncommitted);

        let mut embed = WincEmbed::new(960.0, 520.0, 2.0, true, 13.0).unwrap();
        assert!(embed.open_file(&path, false));
        embed.set_blame_gutter_visible(true);
        embed.set_inline_blame_visible(true);
        embed.set_blame_wire(Some(&wire));
        assert!(embed.status().blame_gutter_visible);
        assert!(embed.status().inline_blame_visible);
        assert!(embed.status().has_blame_data);
        assert!(render_embed(&mut embed));

        // Hovering inside the left blame gutter highlights commit 0 and requests pointing hand.
        embed.handle_mouse_move_with_mods(40.0, 10.0, false);
        assert_eq!(embed.hovered_blame_commit, Some(0));
        assert_eq!(embed.status().cursor_kind, WincCursorKind::PointingHand);

        // Clicking inside the left blame gutter emits WincActionKind::BlameClick with commit details.
        embed.handle_mouse_down_with_mods(40.0, 10.0, 1, false, false, false);
        embed.handle_mouse_up();
        let action = embed.take_action().expect("blame click action");
        assert_eq!(action.kind, WincActionKind::BlameClick);
        assert!(action.payload.contains("a1b2c3d4e5f60718293a4b5c6d7e8f9012345678"));
        assert!(action.payload.contains("Alice"));
        assert!(action.payload.contains("feat: add alpha and beta"));

        // Turning both gutter & inline blame off releases blame data cleanly.
        embed.set_blame_gutter_visible(false);
        embed.set_inline_blame_visible(false);
        assert!(!embed.status().has_blame_data);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn markdown_preview_details_block_toggles_table_and_preserves_summary_links() {
        let md = concat!(
            "<details>\n",
            "<summary>Compare <a href=\"https://example.com/table\">spec</a> details</summary>\n\n",
            "| Column A | Column B |\n",
            "| --- | --- |\n",
            "| AlphaCell | BetaCell |\n",
            "| GammaCell | DeltaCell |\n\n",
            "</details>"
        );

        let mut embed = WincEmbed::new(720.0, 480.0, 2.0, true, 13.5).unwrap();
        assert!(embed.open_markdown_text(md, None, true, None));
        let initial_expanded_h = embed.markdown_content_height(720.0);
        assert!(render_embed(&mut embed));

        // Inline conversation/markdown previews default-expand <details> blocks containing a table.
        embed.handle_command(WincCommand::SelectAll, false, false);
        let initial = embed.copy_selection().expect("initial expanded selection");
        assert!(initial.contains("AlphaCell"));
        assert!(initial.contains("DeltaCell"));
        embed.clear_selection();

        // Click away from the inline link on the <summary> row -> collapses the table.
        embed.handle_mouse_down(500.0, 12.0, 1, false);
        embed.handle_mouse_up();
        assert!(
            embed.take_action().is_none(),
            "clicking <details> in MarkdownPreview must not emit OpenFile"
        );
        let collapsed_h = embed.markdown_content_height(720.0);
        assert!(
            initial_expanded_h > collapsed_h + 40.0,
            "collapsing <details> table should decrease preview height ({initial_expanded_h} -> {collapsed_h})"
        );
        assert!(render_embed(&mut embed));

        embed.handle_command(WincCommand::SelectAll, false, false);
        let after_collapse = embed.copy_selection().expect("collapsed selection");
        assert!(!after_collapse.contains("AlphaCell"));
        embed.clear_selection();

        // Click again -> re-expands back to initial expanded height.
        embed.handle_mouse_down(500.0, 12.0, 1, false);
        embed.handle_mouse_up();
        assert!(embed.take_action().is_none());
        let reexpanded_h = embed.markdown_content_height(720.0);
        assert!(
            (reexpanded_h - initial_expanded_h).abs() < 1.0,
            "re-expanding <details> should restore height ({reexpanded_h} vs {initial_expanded_h})"
        );
        assert!(render_embed(&mut embed));

        // Clicking an inline link inside <summary> opens the URL instead of toggling <details>.
        let link_rect = match &embed.content {
            ContentMode::PreviewOnly {
                preview: PreviewState::Markdown(md),
                ..
            } => md
                .link_rect_matching(|u| u == "https://example.com/table")
                .expect("inline link inside summary"),
            _ => panic!("expected markdown preview"),
        };
        embed.handle_mouse_down(
            link_rect.x + link_rect.w * 0.5,
            link_rect.y + link_rect.h * 0.5,
            1,
            false,
        );
        embed.handle_mouse_up();
        let action = embed.take_action().expect("inline link open action");
        assert_eq!(action.kind, WincActionKind::OpenUrl);
        assert_eq!(action.payload, "https://example.com/table");
        assert!(
            (embed.markdown_content_height(720.0) - initial_expanded_h).abs() < 1.0,
            "clicking inline link inside <summary> must not toggle <details>"
        );

        // Standalone document preview (inline_mode = false) preserves raw HTML <details> default (collapsed).
        let mut doc_embed = WincEmbed::new(720.0, 480.0, 2.0, true, 13.5).unwrap();
        assert!(doc_embed.open_markdown_text(md, None, false, None));
        assert!(render_embed(&mut doc_embed));
        doc_embed.handle_command(WincCommand::SelectAll, false, false);
        let doc_initial = doc_embed.copy_selection().expect("doc initial selection");
        assert!(!doc_initial.contains("AlphaCell"));
    }
}
