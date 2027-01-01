//! Native three-way merge model, synchronized scrolling, and Winc CPU-rasterized
//! three-pane renderer (Left: Ours | Center: Editable Result | Right: Theirs)
//! with IntelliJ-style Bezier connector ribbons and clickable `»` / `«` / `×` gutter actions.

use std::ops::Range;

use ropey::Rope;
use winc_core::diff::line_hunks;
use winc_core::text::MAX_LINE_CHARS;
use winc_core::{Lines, Selection};
use winc_editor::diff_view::DiffSide;
use winc_editor::{Document, DocumentId};
use winc_render::{Color, FontKind, Frame, Rect};
use winc_syntax::{Language, Token, highlight_line};

use crate::palette::{DiffShade, Palette};
use crate::render::{
    DIFF_EDGE_W, GUTTER_PAD_LEFT, GUTTER_PAD_RIGHT, LayoutMetrics, SCROLLBAR_HIT_W, TEXT_PAD,
    col_x, diff_side_line_chars, digit_count, display_width_str, doc_line_chars,
    draw_highlighted_line, draw_horizontal_scrollbar, draw_vertical_scrollbar,
};

pub const MERGE_HEADER_H: f32 = 26.0;
pub const MERGE_RIBBON_W: f32 = 42.0;
const MAX_UNDO_DEPTH: usize = 120;
const HIGHLIGHT_BUDGET: usize = 2_000;

/// Visual classification of how one side differs from Base.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SideChangeKind {
    None,
    Added,
    Deleted,
    Modified,
}

/// Semantic kind of an aligned three-way region.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MergeRegionKind {
    Unchanged,
    OursOnly,
    TheirsOnly,
    BothIdentical,
    Conflict,
}

/// Per-side resolution state for a region.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SideResolution {
    NotApplicable,
    Pending,
    Accepted,
    Ignored,
}

/// One aligned block spanning Base, Ours (Left), Result (Center), and Theirs (Right).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MergeRegion {
    pub id: usize,
    pub kind: MergeRegionKind,
    pub left_change: SideChangeKind,
    pub right_change: SideChangeKind,
    pub base: Range<usize>,
    pub ours: Range<usize>,
    pub theirs: Range<usize>,
    pub result: Range<usize>,
    pub left_state: SideResolution,
    pub right_state: SideResolution,
    pub manually_edited: bool,
}

impl MergeRegion {
    pub fn is_conflict(&self) -> bool {
        self.kind == MergeRegionKind::Conflict
    }

    pub fn is_non_conflicting_change(&self) -> bool {
        matches!(
            self.kind,
            MergeRegionKind::OursOnly | MergeRegionKind::TheirsOnly
        )
    }

    pub fn is_change_or_conflict(&self) -> bool {
        self.kind != MergeRegionKind::Unchanged
    }

    pub fn is_resolved(&self) -> bool {
        if self.manually_edited {
            return true;
        }
        match self.kind {
            MergeRegionKind::Unchanged | MergeRegionKind::BothIdentical => true,
            MergeRegionKind::OursOnly => self.left_state != SideResolution::Pending,
            MergeRegionKind::TheirsOnly => self.right_state != SideResolution::Pending,
            MergeRegionKind::Conflict => {
                self.left_state != SideResolution::Pending
                    && self.right_state != SideResolution::Pending
            }
        }
    }

    pub fn is_left_actionable(&self) -> bool {
        !self.manually_edited && self.left_state == SideResolution::Pending
    }

    pub fn is_right_actionable(&self) -> bool {
        !self.manually_edited && self.right_state == SideResolution::Pending
    }
}

/// Interactive button hit target rendered inside one of the two connector ribbons.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MergeGutterAction {
    AcceptLeft(usize),
    IgnoreLeft(usize),
    AcceptRight(usize),
    IgnoreRight(usize),
}

#[derive(Debug, Clone, Copy)]
pub struct MergeGutterHit {
    pub rect: Rect,
    pub action: MergeGutterAction,
}

#[derive(Debug, Clone, Copy)]
pub struct MergeRibbonHit {
    pub ribbon_rect: Rect,
    pub min_y: f32,
    pub max_y: f32,
    pub region_id: usize,
}

#[derive(Debug, Clone)]
struct MergeSnapshot {
    center_lines: Vec<String>,
    regions: Vec<MergeRegion>,
    focused_region_id: Option<usize>,
}

/// Geometry of the three-pane Winc merge viewport.
#[derive(Debug, Clone, Copy)]
pub struct ThreeWayLayout {
    pub header_left: Rect,
    pub header_center: Rect,
    pub header_right: Rect,
    pub body_y: f32,
    pub body_h: f32,
    pub left_gutter: Rect,
    pub left_text: Rect,
    pub left_ribbon: Rect,
    pub center_gutter: Rect,
    pub center_text: Rect,
    pub right_ribbon: Rect,
    pub right_gutter: Rect,
    pub right_text: Rect,
}

impl ThreeWayLayout {
    pub fn compute(
        lm: LayoutMetrics,
        left_lines: usize,
        center_lines: usize,
        right_lines: usize,
    ) -> Self {
        let header_h = MERGE_HEADER_H.min(lm.height * 0.25);
        let body_y = header_h;
        let body_h = (lm.height - body_y).max(1.0);
        let ribbon_w = MERGE_RIBBON_W;
        let avail = (lm.width - ribbon_w * 2.0).max(3.0);
        let left_w = (avail / 3.0).floor().max(1.0);
        let right_w = (avail / 3.0).floor().max(1.0);
        let center_w = (avail - left_w - right_w).max(1.0);

        let gutter_w = |lines: usize, pane_w: f32| -> f32 {
            let digits = digit_count(lines);
            let raw = (GUTTER_PAD_LEFT + digits as f32 * lm.cell + GUTTER_PAD_RIGHT).ceil();
            raw.min((pane_w * 0.35).max(24.0))
        };

        let lg_w = gutter_w(left_lines, left_w);
        let cg_w = gutter_w(center_lines, center_w);
        let rg_w = gutter_w(right_lines, right_w);

        let left_x = 0.0;
        let lr_x = left_w;
        let center_x = lr_x + ribbon_w;
        let rr_x = center_x + center_w;
        let right_x = rr_x + ribbon_w;

        Self {
            header_left: Rect::new(left_x, 0.0, left_w, header_h),
            header_center: Rect::new(center_x, 0.0, center_w, header_h),
            header_right: Rect::new(right_x, 0.0, right_w, header_h),
            body_y,
            body_h,
            left_gutter: Rect::new(left_x, body_y, lg_w, body_h),
            left_text: Rect::new(left_x + lg_w, body_y, (left_w - lg_w).max(0.0), body_h),
            left_ribbon: Rect::new(lr_x, body_y, ribbon_w, body_h),
            center_gutter: Rect::new(center_x, body_y, cg_w, body_h),
            center_text: Rect::new(center_x + cg_w, body_y, (center_w - cg_w).max(0.0), body_h),
            right_ribbon: Rect::new(rr_x, body_y, ribbon_w, body_h),
            right_gutter: Rect::new(right_x, body_y, rg_w, body_h),
            right_text: Rect::new(right_x + rg_w, body_y, (right_w - rg_w).max(0.0), body_h),
        }
    }

    pub fn text_rect(&self, pane: usize) -> Rect {
        match pane {
            0 => self.left_text,
            1 => self.center_text,
            _ => self.right_text,
        }
    }
}

/// Complete live state for Winc's native 3-way merge viewport.
pub struct ThreeWayMergeView {
    pub ours: DiffSide,
    pub theirs: DiffSide,
    pub center_doc: Document,
    pub display_name: String,
    pub language: &'static Language,
    pub base_lines: Vec<String>,
    pub ours_lines: Vec<String>,
    pub theirs_lines: Vec<String>,
    pub center_lines: Vec<String>,
    pub line_ending: &'static str,
    pub trailing_newline: bool,
    pub left_title: String,
    pub center_title: String,
    pub right_title: String,
    pub regions: Vec<MergeRegion>,
    pub focused_region_id: Option<usize>,
    pub active_pane: usize,
    pub read_selection: Option<(usize, Selection)>,
    pub scroll_line: f64,
    pub scroll_x: [f32; 3],
    pub hit_buttons: Vec<MergeGutterHit>,
    pub hit_ribbons: Vec<MergeRibbonHit>,
    undo_stack: Vec<MergeSnapshot>,
    redo_stack: Vec<MergeSnapshot>,
    last_synced_revision: u64,
}

impl ThreeWayMergeView {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        doc_id: DocumentId,
        base_text: &str,
        ours_text: &str,
        theirs_text: &str,
        display_name: &str,
        left_title: String,
        center_title: String,
        right_title: String,
        auto_apply_non_conflicting: bool,
    ) -> Self {
        let sample = if !ours_text.is_empty() {
            ours_text
        } else if !theirs_text.is_empty() {
            theirs_text
        } else {
            base_text
        };
        let (line_ending, trailing_newline) = detect_line_format(sample);
        let base_lines = split_lines(base_text);
        let ours_lines = split_lines(ours_text);
        let theirs_lines = split_lines(theirs_text);

        let mut regions = build_regions(&base_lines, &ours_lines, &theirs_lines);
        let mut center_lines = Vec::with_capacity(ours_lines.len().max(theirs_lines.len()));

        for r in &mut regions {
            let start = center_lines.len();
            match r.kind {
                MergeRegionKind::Unchanged => {
                    center_lines.extend_from_slice(&base_lines[r.base.clone()]);
                }
                MergeRegionKind::BothIdentical => {
                    center_lines.extend_from_slice(&ours_lines[r.ours.clone()]);
                }
                MergeRegionKind::OursOnly => {
                    if auto_apply_non_conflicting {
                        center_lines.extend_from_slice(&ours_lines[r.ours.clone()]);
                        r.left_state = SideResolution::Accepted;
                    } else {
                        center_lines.extend_from_slice(&base_lines[r.base.clone()]);
                    }
                }
                MergeRegionKind::TheirsOnly => {
                    if auto_apply_non_conflicting {
                        center_lines.extend_from_slice(&theirs_lines[r.theirs.clone()]);
                        r.right_state = SideResolution::Accepted;
                    } else {
                        center_lines.extend_from_slice(&base_lines[r.base.clone()]);
                    }
                }
                MergeRegionKind::Conflict => {
                    center_lines.extend_from_slice(&base_lines[r.base.clone()]);
                }
            }
            r.result = start..center_lines.len();
        }

        let language = winc_syntax::detect(display_name);
        let ours_joined = join_lines(&ours_lines, line_ending, trailing_newline);
        let theirs_joined = join_lines(&theirs_lines, line_ending, trailing_newline);
        let center_joined = join_lines(&center_lines, line_ending, trailing_newline);

        let ours = DiffSide::new(left_title.clone(), &ours_joined, None, language);
        let theirs = DiffSide::new(right_title.clone(), &theirs_joined, None, language);
        let mut center_doc = Document::from_text(doc_id, &center_joined);
        center_doc.set_language(display_name);
        let last_synced_revision = center_doc.revision;

        let focused = regions
            .iter()
            .find(|r| r.is_conflict() && !r.is_resolved())
            .or_else(|| regions.iter().find(|r| r.is_conflict()))
            .or_else(|| regions.iter().find(|r| r.is_change_or_conflict()))
            .map(|r| r.id);

        let initial_scroll = focused
            .and_then(|id| regions.iter().find(|r| r.id == id))
            .map(|r| r.result.start.saturating_sub(4) as f64)
            .unwrap_or(0.0);

        Self {
            ours,
            theirs,
            center_doc,
            display_name: display_name.to_owned(),
            language,
            base_lines,
            ours_lines,
            theirs_lines,
            center_lines,
            line_ending,
            trailing_newline,
            left_title,
            center_title,
            right_title,
            regions,
            focused_region_id: focused,
            active_pane: 1,
            read_selection: None,
            scroll_line: initial_scroll,
            scroll_x: [0.0; 3],
            hit_buttons: Vec::new(),
            hit_ribbons: Vec::new(),
            undo_stack: Vec::new(),
            redo_stack: Vec::new(),
            last_synced_revision,
        }
    }

    pub fn total_conflicts(&self) -> usize {
        self.regions.iter().filter(|r| r.is_conflict()).count()
    }

    pub fn unresolved_conflicts(&self) -> usize {
        self.regions
            .iter()
            .filter(|r| r.is_conflict() && !r.is_resolved())
            .count()
    }

    pub fn unapplied_non_conflicting(&self) -> usize {
        self.regions
            .iter()
            .filter(|r| r.is_non_conflicting_change() && !r.is_resolved())
            .count()
    }

    pub fn can_undo(&self) -> bool {
        !self.undo_stack.is_empty()
    }

    pub fn can_redo(&self) -> bool {
        !self.redo_stack.is_empty()
    }

    pub fn has_unsaved_changes(&self) -> bool {
        !self.undo_stack.is_empty() || self.center_doc.revision != self.last_synced_revision
    }

    pub fn center_text(&self) -> String {
        self.center_doc
            .text()
            .rope()
            .map(Rope::to_string)
            .unwrap_or_else(|| join_lines(&self.center_lines, self.line_ending, self.trailing_newline))
    }

    pub fn focused_conflict_unresolved(&self) -> bool {
        let target = self
            .focused_region_id
            .and_then(|id| self.regions.iter().find(|r| r.id == id && r.is_conflict()))
            .or_else(|| self.regions.iter().find(|r| r.is_conflict() && !r.is_resolved()));
        target.is_some_and(|r| !r.is_resolved())
    }

    /// Reconciles direct user edits made inside `center_doc` with tracked region line ranges.
    pub fn sync_from_center_doc_if_edited(&mut self) {
        if self.center_doc.revision == self.last_synced_revision {
            return;
        }
        let current_text = self.center_text();
        let new_lines = split_lines(&current_text);
        self.last_synced_revision = self.center_doc.revision;
        if new_lines == self.center_lines {
            return;
        }

        self.push_undo_snapshot();
        reconcile_manual_edit(&self.center_lines, &new_lines, &mut self.regions);
        self.center_lines = new_lines;
    }

    fn push_undo_snapshot(&mut self) {
        self.undo_stack.push(MergeSnapshot {
            center_lines: self.center_lines.clone(),
            regions: self.regions.clone(),
            focused_region_id: self.focused_region_id,
        });
        if self.undo_stack.len() > MAX_UNDO_DEPTH {
            let excess = self.undo_stack.len() - MAX_UNDO_DEPTH;
            self.undo_stack.drain(..excess);
        }
        self.redo_stack.clear();
    }

    fn rebuild_center_doc_from_lines(&mut self) {
        let joined = join_lines(&self.center_lines, self.line_ending, self.trailing_newline);
        let old_sel = self.center_doc.selection;
        let id = self.center_doc.id;
        let mut next = Document::from_text(id, &joined);
        next.set_language(&self.display_name);
        let max_pos = next.text().end_pos();
        next.selection = Selection::new(old_sel.anchor.min(max_pos), old_sel.head.min(max_pos));
        self.center_doc = next;
        self.last_synced_revision = self.center_doc.revision;
    }

    fn replace_center_range(
        &mut self,
        range: Range<usize>,
        replacement: &[String],
        region_index: usize,
    ) {
        let lo = range.start.min(self.center_lines.len());
        let hi = range.end.min(self.center_lines.len()).max(lo);
        self.center_lines
            .splice(lo..hi, replacement.iter().cloned());

        let delta = replacement.len() as isize - (hi - lo) as isize;
        let target = &mut self.regions[region_index];
        let new_end = (target.result.end as isize + delta).max(target.result.start as isize) as usize;
        target.result = target.result.start..new_end;

        if delta != 0 {
            for r in self.regions.iter_mut().skip(region_index + 1) {
                let s = (r.result.start as isize + delta).max(0) as usize;
                let e = (r.result.end as isize + delta).max(s as isize) as usize;
                r.result = s..e;
            }
        }
    }

    // MARK: - Actions

    pub fn undo(&mut self) -> bool {
        self.sync_from_center_doc_if_edited();
        let Some(prev) = self.undo_stack.pop() else {
            return false;
        };
        self.redo_stack.push(MergeSnapshot {
            center_lines: self.center_lines.clone(),
            regions: self.regions.clone(),
            focused_region_id: self.focused_region_id,
        });
        self.center_lines = prev.center_lines;
        self.regions = prev.regions;
        self.focused_region_id = prev.focused_region_id;
        self.rebuild_center_doc_from_lines();
        true
    }

    pub fn redo(&mut self) -> bool {
        self.sync_from_center_doc_if_edited();
        let Some(next) = self.redo_stack.pop() else {
            return false;
        };
        self.undo_stack.push(MergeSnapshot {
            center_lines: self.center_lines.clone(),
            regions: self.regions.clone(),
            focused_region_id: self.focused_region_id,
        });
        self.center_lines = next.center_lines;
        self.regions = next.regions;
        self.focused_region_id = next.focused_region_id;
        self.rebuild_center_doc_from_lines();
        true
    }

    pub fn accept_left(&mut self, region_id: usize) -> bool {
        self.sync_from_center_doc_if_edited();
        let Some(idx) = self.regions.iter().position(|r| r.id == region_id) else {
            return false;
        };
        if !self.regions[idx].is_left_actionable() {
            return false;
        }
        self.push_undo_snapshot();
        let ours_slice = self.ours_lines[self.regions[idx].ours.clone()].to_vec();
        let append = self.regions[idx].is_conflict()
            && self.regions[idx].right_state == SideResolution::Accepted;
        let range = if append {
            let end = self.regions[idx].result.end;
            end..end
        } else {
            self.regions[idx].result.clone()
        };
        self.replace_center_range(range, &ours_slice, idx);
        self.regions[idx].left_state = SideResolution::Accepted;
        self.focused_region_id = Some(region_id);
        self.rebuild_center_doc_from_lines();
        true
    }

    pub fn ignore_left(&mut self, region_id: usize) -> bool {
        self.sync_from_center_doc_if_edited();
        let Some(idx) = self.regions.iter().position(|r| r.id == region_id) else {
            return false;
        };
        if !self.regions[idx].is_left_actionable() {
            return false;
        }
        self.push_undo_snapshot();
        self.regions[idx].left_state = SideResolution::Ignored;
        self.focused_region_id = Some(region_id);
        true
    }

    pub fn accept_right(&mut self, region_id: usize) -> bool {
        self.sync_from_center_doc_if_edited();
        let Some(idx) = self.regions.iter().position(|r| r.id == region_id) else {
            return false;
        };
        if !self.regions[idx].is_right_actionable() {
            return false;
        }
        self.push_undo_snapshot();
        let theirs_slice = self.theirs_lines[self.regions[idx].theirs.clone()].to_vec();
        let append = self.regions[idx].is_conflict()
            && self.regions[idx].left_state == SideResolution::Accepted;
        let range = if append {
            let end = self.regions[idx].result.end;
            end..end
        } else {
            self.regions[idx].result.clone()
        };
        self.replace_center_range(range, &theirs_slice, idx);
        self.regions[idx].right_state = SideResolution::Accepted;
        self.focused_region_id = Some(region_id);
        self.rebuild_center_doc_from_lines();
        true
    }

    pub fn ignore_right(&mut self, region_id: usize) -> bool {
        self.sync_from_center_doc_if_edited();
        let Some(idx) = self.regions.iter().position(|r| r.id == region_id) else {
            return false;
        };
        if !self.regions[idx].is_right_actionable() {
            return false;
        }
        self.push_undo_snapshot();
        self.regions[idx].right_state = SideResolution::Ignored;
        self.focused_region_id = Some(region_id);
        true
    }

    fn active_conflict_id(&self) -> Option<usize> {
        if let Some(id) = self.focused_region_id
            && self
                .regions
                .iter()
                .any(|r| r.id == id && r.is_conflict() && !r.is_resolved())
        {
            return Some(id);
        }
        self.regions
            .iter()
            .find(|r| r.is_conflict() && !r.is_resolved())
            .or_else(|| self.regions.iter().find(|r| r.is_conflict()))
            .map(|r| r.id)
    }

    pub fn accept_left_focused(&mut self) -> bool {
        self.sync_from_center_doc_if_edited();
        let Some(id) = self.active_conflict_id() else {
            return false;
        };
        let Some(idx) = self.regions.iter().position(|r| r.id == id) else {
            return false;
        };
        self.push_undo_snapshot();
        let ours_slice = self.ours_lines[self.regions[idx].ours.clone()].to_vec();
        let range = self.regions[idx].result.clone();
        self.replace_center_range(range, &ours_slice, idx);
        self.regions[idx].left_state = SideResolution::Accepted;
        self.regions[idx].right_state = SideResolution::Ignored;
        self.regions[idx].manually_edited = false;
        self.rebuild_center_doc_from_lines();
        self.advance_focus_after(id);
        true
    }

    pub fn accept_right_focused(&mut self) -> bool {
        self.sync_from_center_doc_if_edited();
        let Some(id) = self.active_conflict_id() else {
            return false;
        };
        let Some(idx) = self.regions.iter().position(|r| r.id == id) else {
            return false;
        };
        self.push_undo_snapshot();
        let theirs_slice = self.theirs_lines[self.regions[idx].theirs.clone()].to_vec();
        let range = self.regions[idx].result.clone();
        self.replace_center_range(range, &theirs_slice, idx);
        self.regions[idx].left_state = SideResolution::Ignored;
        self.regions[idx].right_state = SideResolution::Accepted;
        self.regions[idx].manually_edited = false;
        self.rebuild_center_doc_from_lines();
        self.advance_focus_after(id);
        true
    }

    pub fn accept_both_focused(&mut self) -> bool {
        self.sync_from_center_doc_if_edited();
        let Some(id) = self.active_conflict_id() else {
            return false;
        };
        let Some(idx) = self.regions.iter().position(|r| r.id == id) else {
            return false;
        };
        self.push_undo_snapshot();
        let mut combined = self.ours_lines[self.regions[idx].ours.clone()].to_vec();
        combined.extend_from_slice(&self.theirs_lines[self.regions[idx].theirs.clone()]);
        let range = self.regions[idx].result.clone();
        self.replace_center_range(range, &combined, idx);
        self.regions[idx].left_state = SideResolution::Accepted;
        self.regions[idx].right_state = SideResolution::Accepted;
        self.regions[idx].manually_edited = false;
        self.rebuild_center_doc_from_lines();
        self.advance_focus_after(id);
        true
    }

    pub fn apply_all_non_conflicting(&mut self) -> usize {
        self.sync_from_center_doc_if_edited();
        let targets: Vec<usize> = self
            .regions
            .iter()
            .enumerate()
            .filter_map(|(i, r)| (r.is_non_conflicting_change() && !r.is_resolved()).then_some(i))
            .collect();
        if targets.is_empty() {
            return 0;
        }
        self.push_undo_snapshot();
        for idx in &targets {
            let kind = self.regions[*idx].kind;
            let range = self.regions[*idx].result.clone();
            if kind == MergeRegionKind::OursOnly {
                let slice = self.ours_lines[self.regions[*idx].ours.clone()].to_vec();
                self.replace_center_range(range, &slice, *idx);
                self.regions[*idx].left_state = SideResolution::Accepted;
            } else if kind == MergeRegionKind::TheirsOnly {
                let slice = self.theirs_lines[self.regions[*idx].theirs.clone()].to_vec();
                self.replace_center_range(range, &slice, *idx);
                self.regions[*idx].right_state = SideResolution::Accepted;
            }
        }
        self.rebuild_center_doc_from_lines();
        targets.len()
    }

    pub fn resolve_all_conflicts(&mut self, prefer_left: bool) -> usize {
        self.sync_from_center_doc_if_edited();
        let targets: Vec<usize> = self
            .regions
            .iter()
            .enumerate()
            .filter_map(|(i, r)| (r.is_conflict() && !r.is_resolved()).then_some(i))
            .collect();
        if targets.is_empty() {
            return 0;
        }
        self.push_undo_snapshot();
        for idx in &targets {
            let range = self.regions[*idx].result.clone();
            if prefer_left {
                let slice = self.ours_lines[self.regions[*idx].ours.clone()].to_vec();
                self.replace_center_range(range, &slice, *idx);
                self.regions[*idx].left_state = SideResolution::Accepted;
                self.regions[*idx].right_state = SideResolution::Ignored;
            } else {
                let slice = self.theirs_lines[self.regions[*idx].theirs.clone()].to_vec();
                self.replace_center_range(range, &slice, *idx);
                self.regions[*idx].left_state = SideResolution::Ignored;
                self.regions[*idx].right_state = SideResolution::Accepted;
            }
            self.regions[*idx].manually_edited = false;
        }
        self.rebuild_center_doc_from_lines();
        targets.len()
    }

    pub fn reset(&mut self, auto_apply_non_conflicting: bool) {
        self.sync_from_center_doc_if_edited();
        self.push_undo_snapshot();
        let mut rebuilt = Vec::with_capacity(self.ours_lines.len().max(self.theirs_lines.len()));
        for r in &mut self.regions {
            let start = rebuilt.len();
            r.manually_edited = false;
            match r.kind {
                MergeRegionKind::Unchanged => {
                    rebuilt.extend_from_slice(&self.base_lines[r.base.clone()]);
                    r.left_state = SideResolution::NotApplicable;
                    r.right_state = SideResolution::NotApplicable;
                }
                MergeRegionKind::BothIdentical => {
                    rebuilt.extend_from_slice(&self.ours_lines[r.ours.clone()]);
                    r.left_state = SideResolution::Accepted;
                    r.right_state = SideResolution::Accepted;
                }
                MergeRegionKind::OursOnly => {
                    if auto_apply_non_conflicting {
                        rebuilt.extend_from_slice(&self.ours_lines[r.ours.clone()]);
                        r.left_state = SideResolution::Accepted;
                    } else {
                        rebuilt.extend_from_slice(&self.base_lines[r.base.clone()]);
                        r.left_state = SideResolution::Pending;
                    }
                    r.right_state = SideResolution::NotApplicable;
                }
                MergeRegionKind::TheirsOnly => {
                    r.left_state = SideResolution::NotApplicable;
                    if auto_apply_non_conflicting {
                        rebuilt.extend_from_slice(&self.theirs_lines[r.theirs.clone()]);
                        r.right_state = SideResolution::Accepted;
                    } else {
                        rebuilt.extend_from_slice(&self.base_lines[r.base.clone()]);
                        r.right_state = SideResolution::Pending;
                    }
                }
                MergeRegionKind::Conflict => {
                    rebuilt.extend_from_slice(&self.base_lines[r.base.clone()]);
                    r.left_state = SideResolution::Pending;
                    r.right_state = SideResolution::Pending;
                }
            }
            r.result = start..rebuilt.len();
        }
        self.center_lines = rebuilt;
        self.focused_region_id = self
            .regions
            .iter()
            .find(|r| r.is_conflict())
            .or_else(|| self.regions.iter().find(|r| r.is_change_or_conflict()))
            .map(|r| r.id);
        self.rebuild_center_doc_from_lines();
        if let Some(id) = self.focused_region_id {
            self.scroll_to_region(id);
        }
    }

    pub fn navigate_conflict(&mut self, delta: i32) -> bool {
        let mut targets: Vec<usize> = self
            .regions
            .iter()
            .filter(|r| r.is_conflict() && !r.is_resolved())
            .map(|r| r.id)
            .collect();
        if targets.is_empty() {
            targets = self
                .regions
                .iter()
                .filter(|r| r.is_conflict())
                .map(|r| r.id)
                .collect();
        }
        if targets.is_empty() {
            return false;
        }
        let next_id = if let Some(cur) = self.focused_region_id
            && let Some(pos) = targets.iter().position(|&id| id == cur)
        {
            let n = targets.len() as isize;
            let idx = ((pos as isize + delta as isize) % n + n) % n;
            targets[idx as usize]
        } else if delta >= 0 {
            targets[0]
        } else {
            targets[targets.len() - 1]
        };
        self.focused_region_id = Some(next_id);
        self.scroll_to_region(next_id);
        true
    }

    fn advance_focus_after(&mut self, resolved_id: usize) {
        let next = self
            .regions
            .iter()
            .find(|r| r.is_conflict() && !r.is_resolved() && r.id > resolved_id)
            .or_else(|| self.regions.iter().find(|r| r.is_conflict() && !r.is_resolved()))
            .map(|r| r.id);
        if let Some(id) = next {
            self.focused_region_id = Some(id);
            self.scroll_to_region(id);
        } else {
            self.focused_region_id = Some(resolved_id);
        }
    }

    pub fn scroll_to_region(&mut self, region_id: usize) {
        if let Some(r) = self.regions.iter().find(|r| r.id == region_id) {
            self.scroll_line = r.result.start.saturating_sub(4) as f64;
        }
    }

    /// Maps a fractional line index from `from_pane` (`0=Left, 1=Center, 2=Right`)
    /// to the aligned fractional line index in `to_pane`.
    pub fn map_line(&self, line: f64, from_pane: usize, to_pane: usize) -> f64 {
        if from_pane == to_pane || self.regions.is_empty() {
            return line.max(0.0);
        }
        for r in &self.regions {
            let src = pane_range(r, from_pane);
            let dst = pane_range(r, to_pane);
            if line < src.start as f64 {
                return dst.start as f64;
            }
            if line <= src.end as f64 {
                let src_len = src.len() as f64;
                if src_len <= 0.0 {
                    return dst.start as f64;
                }
                let t = (line - src.start as f64) / src_len;
                return dst.start as f64 + t * dst.len() as f64;
            }
        }
        self.regions
            .last()
            .map(|r| pane_range(r, to_pane).end as f64)
            .unwrap_or(0.0)
    }

    pub fn side_scroll_for(&self, pane: usize, visible_rows: f64) -> f64 {
        if pane == 1 {
            return self.scroll_line.max(0.0);
        }
        let anchor_offset = visible_rows * 0.30;
        let center_max = (self.center_doc.text().line_count() as f64 - visible_rows).max(0.0);
        let side_lines = match pane {
            0 => self.ours.text.line_count(),
            _ => self.theirs.text.line_count(),
        };
        let side_max = (side_lines as f64 - visible_rows).max(0.0);

        if self.scroll_line <= 0.05 {
            return 0.0;
        }
        if center_max > 0.0 && self.scroll_line >= center_max - 0.05 {
            return side_max;
        }

        let center_focal = self.scroll_line + anchor_offset;
        let mapped = self.map_line(center_focal, 1, pane);
        (mapped - anchor_offset).clamp(0.0, side_max)
    }

    pub fn layout(&self, lm: LayoutMetrics) -> ThreeWayLayout {
        ThreeWayLayout::compute(
            lm,
            self.ours.text.line_count().max(1),
            self.center_doc.text().line_count().max(1),
            self.theirs.text.line_count().max(1),
        )
    }

    pub fn max_scroll_x(&self, pane: usize, text_rect: Rect, lm: LayoutMetrics, tab_width: usize) -> f32 {
        let visible_rows = (text_rect.h / lm.line_height).max(1.0) as f64;
        let scroll = self.side_scroll_for(pane, visible_rows);
        let first = scroll.floor().max(0.0) as usize;
        let count = (text_rect.h / lm.line_height).ceil() as usize + 2;
        let mut max_cells = 0usize;

        match pane {
            0 => {
                let total = self.ours.text.line_count();
                for line in first..(first + count).min(total) {
                    let chars = diff_side_line_chars(&self.ours, line);
                    max_cells = max_cells.max(line_cells(&chars, tab_width));
                }
            }
            1 => {
                let total = self.center_doc.text().line_count();
                for line in first..(first + count).min(total) {
                    let chars = doc_line_chars(&self.center_doc, line);
                    max_cells = max_cells.max(line_cells(&chars, tab_width));
                }
            }
            _ => {
                let total = self.theirs.text.line_count();
                for line in first..(first + count).min(total) {
                    let chars = diff_side_line_chars(&self.theirs, line);
                    max_cells = max_cells.max(line_cells(&chars, tab_width));
                }
            }
        }

        let content_w = TEXT_PAD + max_cells as f32 * lm.cell + TEXT_PAD * 2.0;
        (content_w - text_rect.w).max(0.0)
    }
}

fn pane_range(r: &MergeRegion, pane: usize) -> Range<usize> {
    match pane {
        0 => r.ours.clone(),
        1 => r.result.clone(),
        _ => r.theirs.clone(),
    }
}

fn line_cells(chars: &[char], tab_width: usize) -> usize {
    let mut cell = 0usize;
    for &ch in chars {
        cell += winc_core::text::char_cells(ch, cell, tab_width);
    }
    cell
}

// MARK: - Winc Frame Renderer

#[allow(clippy::too_many_arguments)]
pub fn draw_merge_three_way(
    frame: &mut Frame<'_>,
    merge: &mut ThreeWayMergeView,
    lm: LayoutMetrics,
    palette: &Palette,
    tab_width: usize,
    focused: bool,
    caret_visible: bool,
    preedit: &str,
    mouse: Option<(f32, f32)>,
) -> Option<Rect> {
    merge.sync_from_center_doc_if_edited();

    let layout = merge.layout(lm);
    let visible_rows = (layout.body_h / lm.line_height).max(1.0) as f64;
    let left_scroll = merge.side_scroll_for(0, visible_rows);
    let center_scroll = merge.scroll_line.max(0.0);
    let right_scroll = merge.side_scroll_for(2, visible_rows);

    let max_sx = [
        merge.max_scroll_x(0, layout.left_text, lm, tab_width),
        merge.max_scroll_x(1, layout.center_text, lm, tab_width),
        merge.max_scroll_x(2, layout.right_text, lm, tab_width),
    ];
    for p in 0..3 {
        merge.scroll_x[p] = merge.scroll_x[p].clamp(0.0, max_sx[p]);
    }

    // Background & pane headers.
    frame.rect(frame.bounds(), palette.background);
    draw_merge_headers(frame, merge, layout, lm, palette);

    // Gutter backgrounds & ribbon channels.
    frame.rect(layout.left_gutter, palette.gutter_bg);
    frame.rect(layout.center_gutter, palette.gutter_bg);
    frame.rect(layout.right_gutter, palette.gutter_bg);
    frame.rect(layout.left_ribbon, palette.frame_bg);
    frame.rect(layout.right_ribbon, palette.frame_bg);

    // Hairline dividers around gutters and ribbons.
    for x in [
        layout.left_gutter.right(),
        layout.left_ribbon.x,
        layout.left_ribbon.right() - 1.0,
        layout.center_gutter.right(),
        layout.right_ribbon.x,
        layout.right_ribbon.right() - 1.0,
        layout.right_gutter.right(),
    ] {
        frame.rect(Rect::new(x, layout.body_y, 1.0, layout.body_h), palette.divider);
    }

    let regions_snapshot = merge.regions.clone();
    let focused_id = merge.focused_region_id;
    let active_pane = merge.active_pane;
    let read_sel = merge.read_selection;

    // 1. Left pane (Ours, read-only, Winc syntax highlighted)
    draw_read_side_pane(
        frame,
        0,
        &mut merge.ours,
        &regions_snapshot,
        focused_id,
        layout.left_gutter,
        layout.left_text,
        left_scroll,
        merge.scroll_x[0],
        read_sel.filter(|(p, _)| *p == 0).map(|(_, s)| s),
        focused && active_pane == 0,
        lm,
        palette,
        tab_width,
    );

    // 2. Center pane (Result, editable Winc Document with syntax highlighting, caret, IME)
    let caret_rect = draw_center_editable_pane(
        frame,
        &mut merge.center_doc,
        &regions_snapshot,
        focused_id,
        layout.center_gutter,
        layout.center_text,
        center_scroll,
        merge.scroll_x[1],
        focused && active_pane == 1,
        caret_visible,
        preedit,
        lm,
        palette,
        tab_width,
    );

    // 3. Right pane (Theirs, read-only, Winc syntax highlighted)
    draw_read_side_pane(
        frame,
        2,
        &mut merge.theirs,
        &regions_snapshot,
        focused_id,
        layout.right_gutter,
        layout.right_text,
        right_scroll,
        merge.scroll_x[2],
        read_sel.filter(|(p, _)| *p == 2).map(|(_, s)| s),
        focused && active_pane == 2,
        lm,
        palette,
        tab_width,
    );

    // 4. Bezier connector ribbons & interactive >> / << / × buttons
    merge.hit_buttons.clear();
    merge.hit_ribbons.clear();
    draw_connector_ribbon(
        frame,
        0,
        &regions_snapshot,
        focused_id,
        layout.left_ribbon,
        left_scroll,
        center_scroll,
        lm,
        palette,
        mouse,
        &mut merge.hit_buttons,
        &mut merge.hit_ribbons,
    );
    draw_connector_ribbon(
        frame,
        2,
        &regions_snapshot,
        focused_id,
        layout.right_ribbon,
        right_scroll,
        center_scroll,
        lm,
        palette,
        mouse,
        &mut merge.hit_buttons,
        &mut merge.hit_ribbons,
    );

    // 5. Scrollbars (matching Winc DiffSideBySide)
    draw_vertical_scrollbar(
        frame,
        lm.width,
        lm.height,
        center_scroll,
        merge.center_doc.text().line_count().max(1) as f64,
        visible_rows,
        palette,
        None,
    );
    draw_horizontal_scrollbar(frame, layout.left_text, merge.scroll_x[0], max_sx[0], palette);
    draw_horizontal_scrollbar(frame, layout.center_text, merge.scroll_x[1], max_sx[1], palette);
    let right_h_track = Rect::new(
        layout.right_text.x,
        layout.right_text.y,
        (layout.right_text.w - SCROLLBAR_HIT_W).max(0.0),
        layout.right_text.h,
    );
    draw_horizontal_scrollbar(frame, right_h_track, merge.scroll_x[2], max_sx[2], palette);

    caret_rect
}

fn draw_merge_headers(
    frame: &mut Frame<'_>,
    merge: &ThreeWayMergeView,
    layout: ThreeWayLayout,
    lm: LayoutMetrics,
    palette: &Palette,
) {
    let header_bar = Rect::new(0.0, 0.0, lm.width, layout.body_y);
    frame.rect(header_bar, palette.popup_bg);
    frame.rect(
        Rect::new(0.0, layout.body_y - 1.0, lm.width, 1.0),
        palette.divider,
    );
    for x in [
        layout.left_ribbon.x,
        layout.left_ribbon.right() - 1.0,
        layout.right_ribbon.x,
        layout.right_ribbon.right() - 1.0,
    ] {
        frame.rect(Rect::new(x, 0.0, 1.0, layout.body_y), palette.divider);
    }

    let font = (lm.ui_font_size - 0.5).max(10.5);
    let baseline = ((layout.body_y + font * 0.72) * 0.5).round();
    let headers = [
        (layout.header_left, merge.left_title.as_str(), palette.text_muted),
        (layout.header_center, merge.center_title.as_str(), palette.text),
        (layout.header_right, merge.right_title.as_str(), palette.text_muted),
    ];
    for (rect, title, color) in headers {
        frame.text(
            FontKind::Ui,
            font,
            rect.x + 10.0,
            baseline,
            title,
            color,
            Rect::new(rect.x + 4.0, rect.y, (rect.w - 8.0).max(0.0), rect.h),
        );
    }
}

#[allow(clippy::too_many_arguments)]
fn draw_read_side_pane(
    frame: &mut Frame<'_>,
    pane: usize,
    side: &mut DiffSide,
    regions: &[MergeRegion],
    focused_id: Option<usize>,
    gutter: Rect,
    text_rect: Rect,
    scroll: f64,
    scroll_x: f32,
    selection: Option<Selection>,
    pane_focused: bool,
    lm: LayoutMetrics,
    palette: &Palette,
    tab_width: usize,
) {
    let lh = lm.line_height;
    let body_y = text_rect.y;
    let total = side.text.line_count();

    // Draw hunk / conflict backgrounds and insertion hairlines.
    for r in regions {
        let is_focused = Some(r.id) == focused_id;
        let Some(shade) = merge_region_shade(palette, r, pane, is_focused) else {
            continue;
        };
        let range = pane_range(r, pane);
        let y0 = body_y + (range.start as f64 - scroll) as f32 * lh;
        let y1 = if range.is_empty() {
            y0 + 2.0
        } else {
            body_y + (range.end as f64 - scroll) as f32 * lh
        };
        if y1 < body_y - 2.0 || y0 > text_rect.bottom() + 2.0 {
            continue;
        }
        if range.is_empty() {
            frame.rect_clipped(
                Rect::new(text_rect.x, y0 - 1.0, text_rect.w, 2.0),
                shade.edge,
                0.0,
                text_rect,
            );
        } else {
            let h = y1 - y0;
            frame.rect_clipped(Rect::new(gutter.x, y0, gutter.w, h), shade.line, 0.0, gutter);
            frame.rect_clipped(Rect::new(text_rect.x, y0, text_rect.w, h), shade.line, 0.0, text_rect);
            frame.rect_clipped(
                Rect::new(text_rect.x, y0, DIFF_EDGE_W, h),
                shade.edge,
                0.0,
                text_rect,
            );
            if is_focused && r.is_conflict() && !r.is_resolved() {
                frame.rect_clipped(Rect::new(text_rect.x, y0, text_rect.w, 1.5), shade.edge, 0.0, text_rect);
                frame.rect_clipped(
                    Rect::new(text_rect.x, y1 - 1.5, text_rect.w, 1.5),
                    shade.edge,
                    0.0,
                    text_rect,
                );
            }
        }
    }

    let first = scroll.floor().max(0.0) as usize;
    let visible = (text_rect.h / lh).ceil() as usize + 2;
    let end = (first + visible).min(total);
    let mut tokens: Vec<Token> = Vec::with_capacity(32);
    let mut num_buf = String::with_capacity(12);
    let origin_x = text_rect.x + TEXT_PAD - scroll_x;

    let (has_sel, sel_start, sel_end) = match selection {
        Some(sel) if !sel.is_empty() => {
            let r = sel.range();
            (true, r.start, r.end)
        }
        _ => (false, 0, 0),
    };

    for line in first..end {
        let y = body_y + (line as f64 - scroll) as f32 * lh;
        num_buf.clear();
        use std::fmt::Write as _;
        let _ = write!(&mut num_buf, "{}", line + 1);
        let nx = gutter.right() - GUTTER_PAD_RIGHT - num_buf.len() as f32 * lm.cell;
        frame.text(
            FontKind::Mono,
            lm.font_size,
            nx,
            y + lm.baseline_offset,
            &num_buf,
            palette.gutter_text,
            gutter,
        );

        let chars = diff_side_line_chars(side, line);

        if has_sel {
            let line_start = side.text.line_start(line);
            let line_end = line_start + chars.len();
            if sel_end >= line_start && sel_start <= line_end {
                let from_col = sel_start.saturating_sub(line_start).min(chars.len());
                let to_col = sel_end.saturating_sub(line_start).min(chars.len());
                let x0 = origin_x + col_x(&chars, from_col, tab_width, lm.cell);
                let mut x1 = origin_x + col_x(&chars, to_col, tab_width, lm.cell);
                if sel_end > line_end {
                    x1 += lm.cell * 0.6;
                }
                if x1 > x0 {
                    let col = if pane_focused {
                        palette.selection
                    } else {
                        palette.selection_inactive
                    };
                    frame.rect_clipped(Rect::new(x0, y, x1 - x0, lh), col, 0.0, text_rect);
                }
            }
        }

        let state = side
            .highlighter
            .state_at(&side.text, line, HIGHLIGHT_BUDGET)
            .unwrap_or_else(|| side.highlighter.state_near(&side.text, line, 64));
        let lang = side.highlighter.language();
        tokens.clear();
        if chars.len() <= MAX_LINE_CHARS {
            let _ = highlight_line(lang, &chars, state, &mut tokens);
        }
        draw_highlighted_line(
            frame,
            &chars,
            &tokens,
            origin_x,
            y + lm.baseline_offset,
            lm,
            tab_width,
            text_rect,
            palette,
            None,
        );
    }
}

#[allow(clippy::too_many_arguments)]
fn draw_center_editable_pane(
    frame: &mut Frame<'_>,
    doc: &mut Document,
    regions: &[MergeRegion],
    focused_id: Option<usize>,
    gutter: Rect,
    text_rect: Rect,
    scroll: f64,
    scroll_x: f32,
    pane_focused: bool,
    caret_visible: bool,
    preedit: &str,
    lm: LayoutMetrics,
    palette: &Palette,
    tab_width: usize,
) -> Option<Rect> {
    let lh = lm.line_height;
    let body_y = text_rect.y;
    let total = doc.text().line_count();
    let sel = doc.selection;
    let (caret_line, caret_col) = doc.text().pos_to_line_col(sel.head);

    // Draw active line subtle band.
    let active_y = body_y + (caret_line as f64 - scroll) as f32 * lh;
    if pane_focused && active_y + lh >= body_y && active_y <= text_rect.bottom() {
        frame.rect_clipped(
            Rect::new(text_rect.x, active_y, text_rect.w, lh),
            palette.active_line,
            0.0,
            text_rect,
        );
    }

    // Draw hunk / conflict bands.
    for r in regions {
        let is_focused = Some(r.id) == focused_id;
        let Some(shade) = merge_region_shade(palette, r, 1, is_focused) else {
            continue;
        };
        let range = r.result.clone();
        let y0 = body_y + (range.start as f64 - scroll) as f32 * lh;
        let y1 = if range.is_empty() {
            y0 + 2.0
        } else {
            body_y + (range.end as f64 - scroll) as f32 * lh
        };
        if y1 < body_y - 2.0 || y0 > text_rect.bottom() + 2.0 {
            continue;
        }
        if range.is_empty() {
            frame.rect_clipped(
                Rect::new(text_rect.x, y0 - 1.0, text_rect.w, 2.0),
                shade.edge,
                0.0,
                text_rect,
            );
        } else {
            let h = y1 - y0;
            frame.rect_clipped(Rect::new(gutter.x, y0, gutter.w, h), shade.line, 0.0, gutter);
            frame.rect_clipped(Rect::new(text_rect.x, y0, text_rect.w, h), shade.line, 0.0, text_rect);
            frame.rect_clipped(
                Rect::new(text_rect.x, y0, DIFF_EDGE_W, h),
                shade.edge,
                0.0,
                text_rect,
            );
            if is_focused && r.is_conflict() && !r.is_resolved() {
                frame.rect_clipped(Rect::new(text_rect.x, y0, text_rect.w, 1.5), shade.edge, 0.0, text_rect);
                frame.rect_clipped(
                    Rect::new(text_rect.x, y1 - 1.5, text_rect.w, 1.5),
                    shade.edge,
                    0.0,
                    text_rect,
                );
            }
        }
    }

    let first = scroll.floor().max(0.0) as usize;
    let visible = (text_rect.h / lh).ceil() as usize + 2;
    let end = (first + visible).min(total);
    let mut tokens: Vec<Token> = Vec::with_capacity(32);
    let mut num_buf = String::with_capacity(12);
    let origin_x = text_rect.x + TEXT_PAD - scroll_x;
    let has_sel = !sel.is_empty();
    let sel_range = sel.range();
    let (sel_start, sel_end) = (sel_range.start, sel_range.end);
    let mut caret_rect = None;

    for line in first..end {
        let y = body_y + (line as f64 - scroll) as f32 * lh;
        num_buf.clear();
        use std::fmt::Write as _;
        let _ = write!(&mut num_buf, "{}", line + 1);
        let nx = gutter.right() - GUTTER_PAD_RIGHT - num_buf.len() as f32 * lm.cell;
        let num_color = if pane_focused && line == caret_line {
            palette.gutter_active
        } else {
            palette.gutter_text
        };
        frame.text(
            FontKind::Mono,
            lm.font_size,
            nx,
            y + lm.baseline_offset,
            &num_buf,
            num_color,
            gutter,
        );

        let chars = doc_line_chars(doc, line);

        if has_sel {
            let line_start = doc.text().line_start(line);
            let line_end = line_start + chars.len();
            if sel_end >= line_start && sel_start <= line_end {
                let from_col = sel_start.saturating_sub(line_start).min(chars.len());
                let to_col = sel_end.saturating_sub(line_start).min(chars.len());
                let x0 = origin_x + col_x(&chars, from_col, tab_width, lm.cell);
                let mut x1 = origin_x + col_x(&chars, to_col, tab_width, lm.cell);
                if sel_end > line_end {
                    x1 += lm.cell * 0.6;
                }
                if x1 > x0 {
                    let col = if pane_focused {
                        palette.selection
                    } else {
                        palette.selection_inactive
                    };
                    frame.rect_clipped(Rect::new(x0, y, x1 - x0, lh), col, 0.0, text_rect);
                }
            }
        }

        let state = doc
            .highlight_state(line, HIGHLIGHT_BUDGET)
            .unwrap_or_else(|| doc.approx_highlight_state(line));
        let lang = doc.highlighter.language();
        tokens.clear();
        if chars.len() <= MAX_LINE_CHARS {
            let _ = highlight_line(lang, &chars, state, &mut tokens);
        }

        let is_caret_line = line == caret_line;
        draw_highlighted_line(
            frame,
            &chars,
            &tokens,
            origin_x,
            y + lm.baseline_offset,
            lm,
            tab_width,
            text_rect,
            palette,
            if pane_focused && is_caret_line && !preedit.is_empty() {
                Some((caret_col.min(chars.len()), preedit))
            } else {
                None
            },
        );

        if is_caret_line {
            let pre_cells = if preedit.is_empty() {
                0.0
            } else {
                display_width_str(preedit, tab_width) as f32 * lm.cell
            };
            let cx = origin_x + col_x(&chars, caret_col.min(chars.len()), tab_width, lm.cell) + pre_cells;
            let crect = Rect::new(cx, y + 1.0, 2.0, (lh - 2.0).max(4.0));
            caret_rect = Some(crect);
            if pane_focused && caret_visible {
                frame.rect_clipped(crect, palette.caret, 0.5, text_rect);
            }
        }
    }

    caret_rect
}

#[allow(clippy::too_many_arguments)]
fn draw_connector_ribbon(
    frame: &mut Frame<'_>,
    outer_pane: usize, // 0 = Left<->Center, 2 = Center<->Right
    regions: &[MergeRegion],
    focused_id: Option<usize>,
    ribbon: Rect,
    outer_scroll: f64,
    center_scroll: f64,
    lm: LayoutMetrics,
    palette: &Palette,
    mouse: Option<(f32, f32)>,
    out_buttons: &mut Vec<MergeGutterHit>,
    out_ribbons: &mut Vec<MergeRibbonHit>,
) {
    let lh = lm.line_height;
    let body_y = ribbon.y;
    let x0 = ribbon.x + 1.0;
    let x1 = ribbon.right() - 1.0;

    // 1. Draw smooth Bezier ribbons first.
    for r in regions {
        let relevant = match r.kind {
            MergeRegionKind::Unchanged => false,
            MergeRegionKind::Conflict | MergeRegionKind::BothIdentical => true,
            MergeRegionKind::OursOnly => outer_pane == 0,
            MergeRegionKind::TheirsOnly => outer_pane == 2,
        };
        if !relevant {
            continue;
        }
        let is_focused = Some(r.id) == focused_id;
        let Some(shade) = merge_region_shade(palette, r, outer_pane, is_focused) else {
            continue;
        };

        let outer_range = pane_range(r, outer_pane);
        let center_range = r.result.clone();
        let oy0 = body_y + (outer_range.start as f64 - outer_scroll) as f32 * lh;
        let oy1 = if outer_range.is_empty() {
            oy0 + 2.0
        } else {
            body_y + (outer_range.end as f64 - outer_scroll) as f32 * lh
        };
        let cy0 = body_y + (center_range.start as f64 - center_scroll) as f32 * lh;
        let cy1 = if center_range.is_empty() {
            cy0 + 2.0
        } else {
            body_y + (center_range.end as f64 - center_scroll) as f32 * lh
        };

        if oy1.max(cy1) < body_y - 12.0 || oy0.min(cy0) > ribbon.bottom() + 12.0 {
            continue;
        }

        let (ly0, ly1, ry0, ry1) = if outer_pane == 0 {
            (oy0, oy1, cy0, cy1)
        } else {
            (cy0, cy1, oy0, oy1)
        };

        let pts = bezier_ribbon_polygon(x0, x1, ly0, ly1, ry0, ry1);
        frame.polygon(&pts, shade.ribbon, ribbon);

        out_ribbons.push(MergeRibbonHit {
            ribbon_rect: ribbon,
            min_y: oy0.min(cy0),
            max_y: oy1.max(cy1),
            region_id: r.id,
        });
    }

    // 2. Draw crisp clickable >> / << / × buttons above ribbons.
    let btn_size = 17.0f32;
    for r in regions {
        let actionable = if outer_pane == 0 {
            r.is_left_actionable()
        } else {
            r.is_right_actionable()
        };
        if !actionable {
            continue;
        }
        let outer_range = pane_range(r, outer_pane);
        let oy0 = body_y + (outer_range.start as f64 - outer_scroll) as f32 * lh;
        let oy1 = if outer_range.is_empty() {
            oy0 + 2.0
        } else {
            body_y + (outer_range.end as f64 - outer_scroll) as f32 * lh
        };
        if oy1 < body_y - 4.0 || oy0 > ribbon.bottom() + 4.0 {
            continue;
        }

        let ideal_y = if oy0 < body_y + 3.0 && oy1 > body_y + 24.0 {
            body_y + 3.0
        } else {
            oy0 + 1.0
        };
        let btn_y = ideal_y.clamp(body_y + 2.0, (ribbon.bottom() - btn_size - 2.0).max(body_y + 2.0));

        let pairs: [(Rect, &str, MergeGutterAction, Color); 2] = if outer_pane == 0 {
            [
                (
                    Rect::new(ribbon.x + 3.0, btn_y, btn_size, btn_size),
                    "»",
                    MergeGutterAction::AcceptLeft(r.id),
                    palette.accent,
                ),
                (
                    Rect::new(ribbon.right() - btn_size - 3.0, btn_y, btn_size, btn_size),
                    "×",
                    MergeGutterAction::IgnoreLeft(r.id),
                    palette.diff_deleted.gutter_text,
                ),
            ]
        } else {
            [
                (
                    Rect::new(ribbon.x + 3.0, btn_y, btn_size, btn_size),
                    "×",
                    MergeGutterAction::IgnoreRight(r.id),
                    palette.diff_deleted.gutter_text,
                ),
                (
                    Rect::new(ribbon.right() - btn_size - 3.0, btn_y, btn_size, btn_size),
                    "«",
                    MergeGutterAction::AcceptRight(r.id),
                    palette.accent,
                ),
            ]
        };

        for (rect, glyph, action, accent) in pairs {
            let hovered = mouse.is_some_and(|(mx, my)| rect.contains(mx, my));
            let bg = if hovered {
                palette.accent_fill.alpha(0.32)
            } else {
                palette.popup_bg
            };
            frame.rect_clipped(rect, bg, 4.0, ribbon);
            let border = if hovered { accent } else { palette.border };
            // Top/bottom/left/right 1px pill edge
            frame.rect_clipped(Rect::new(rect.x, rect.y, rect.w, 1.0), border, 0.0, ribbon);
            frame.rect_clipped(
                Rect::new(rect.x, rect.bottom() - 1.0, rect.w, 1.0),
                border,
                0.0,
                ribbon,
            );
            frame.rect_clipped(Rect::new(rect.x, rect.y, 1.0, rect.h), border, 0.0, ribbon);
            frame.rect_clipped(
                Rect::new(rect.right() - 1.0, rect.y, 1.0, rect.h),
                border,
                0.0,
                ribbon,
            );

            let fg = if hovered { accent } else { palette.text };
            let gx = rect.x + (rect.w - 7.5) * 0.5;
            let gy = rect.y + rect.h * 0.75;
            frame.text(FontKind::Ui, 12.5, gx, gy, glyph, fg, ribbon);
            out_buttons.push(MergeGutterHit { rect, action });
        }
    }
}

fn bezier_ribbon_polygon(
    x0: f32,
    x1: f32,
    ly0: f32,
    ly1: f32,
    ry0: f32,
    ry1: f32,
) -> Vec<(f32, f32)> {
    const STEPS: usize = 8;
    let mut pts = Vec::with_capacity((STEPS + 1) * 2);
    let dx = x1 - x0;
    for i in 0..=STEPS {
        let t = i as f32 / STEPS as f32;
        let ease = t * t * (3.0 - 2.0 * t);
        pts.push((x0 + dx * t, ly0 + (ry0 - ly0) * ease));
    }
    for i in (0..=STEPS).rev() {
        let t = i as f32 / STEPS as f32;
        let ease = t * t * (3.0 - 2.0 * t);
        pts.push((x0 + dx * t, ly1 + (ry1 - ly1) * ease));
    }
    pts
}

fn merge_region_shade(
    palette: &Palette,
    r: &MergeRegion,
    pane: usize,
    is_focused: bool,
) -> Option<DiffShade> {
    match r.kind {
        MergeRegionKind::Unchanged => None,
        MergeRegionKind::BothIdentical => Some(DiffShade {
            line: palette.diff_added.line.alpha(palette.diff_added.line.a * 0.45),
            word: palette.diff_added.word,
            edge: palette.diff_added.edge.alpha(0.45),
            ribbon: palette.diff_added.ribbon.alpha(palette.diff_added.ribbon.a * 0.45),
            gutter_text: palette.diff_added.gutter_text,
        }),
        MergeRegionKind::Conflict => {
            if r.is_resolved() {
                return Some(DiffShade {
                    line: palette.diff_added.line.alpha(palette.diff_added.line.a * 0.40),
                    word: palette.diff_added.word,
                    edge: palette.diff_added.edge.alpha(0.45),
                    ribbon: palette.diff_added.ribbon.alpha(palette.diff_added.ribbon.a * 0.40),
                    gutter_text: palette.diff_added.gutter_text,
                });
            }
            let partial = (r.left_state != SideResolution::Pending)
                != (r.right_state != SideResolution::Pending);
            if partial {
                let side_done = (pane == 0 && r.left_state != SideResolution::Pending)
                    || (pane == 2 && r.right_state != SideResolution::Pending);
                if side_done {
                    return Some(DiffShade {
                        line: palette.diff_added.line.alpha(palette.diff_added.line.a * 0.45),
                        word: palette.diff_added.word,
                        edge: palette.diff_added.edge.alpha(0.55),
                        ribbon: palette.diff_added.ribbon.alpha(palette.diff_added.ribbon.a * 0.45),
                        gutter_text: palette.diff_added.gutter_text,
                    });
                }
                return Some(DiffShade {
                    line: palette.warning.alpha(if palette.dark { 0.17 } else { 0.15 }),
                    word: palette.warning.alpha(0.35),
                    edge: palette.warning.alpha(0.85),
                    ribbon: palette.warning.alpha(0.22),
                    gutter_text: palette.warning,
                });
            }
            let alpha_mul = if is_focused { 1.45 } else { 1.0 };
            Some(DiffShade {
                line: palette.diff_deleted.line.alpha((palette.diff_deleted.line.a * alpha_mul).min(0.38)),
                word: palette.diff_deleted.word,
                edge: palette.diff_deleted.edge,
                ribbon: palette.diff_deleted.ribbon.alpha((palette.diff_deleted.ribbon.a * alpha_mul).min(0.42)),
                gutter_text: palette.diff_deleted.gutter_text,
            })
        }
        MergeRegionKind::OursOnly => {
            if pane == 2 {
                return None;
            }
            Some(non_conflict_shade(palette, r.left_change, r.is_resolved()))
        }
        MergeRegionKind::TheirsOnly => {
            if pane == 0 {
                return None;
            }
            Some(non_conflict_shade(palette, r.right_change, r.is_resolved()))
        }
    }
}

fn non_conflict_shade(palette: &Palette, change: SideChangeKind, applied: bool) -> DiffShade {
    let base = match change {
        SideChangeKind::Added => palette.diff_added,
        SideChangeKind::Deleted => palette.diff_deleted,
        SideChangeKind::Modified | SideChangeKind::None => palette.diff_modified,
    };
    if !applied {
        return base;
    }
    DiffShade {
        line: base.line.alpha(base.line.a * 0.45),
        word: base.word,
        edge: base.edge.alpha(0.45),
        ribbon: base.ribbon.alpha(base.ribbon.a * 0.45),
        gutter_text: base.gutter_text,
    }
}

// MARK: - 3-Way Diff Builder (powered by winc_core::diff::line_hunks)

fn build_regions(base: &[String], ours: &[String], theirs: &[String]) -> Vec<MergeRegion> {
    let base_str = join_lines(base, "\n", !base.is_empty());
    let ours_str = join_lines(ours, "\n", !ours.is_empty());
    let theirs_str = join_lines(theirs, "\n", !theirs.is_empty());

    let ours_edits = line_hunks(&base_str, &ours_str);
    let theirs_edits = line_hunks(&base_str, &theirs_str);

    let mut regions = Vec::new();
    let mut next_id = 0usize;
    let mut base_pos = 0usize;
    let mut ours_pos = 0usize;
    let mut theirs_pos = 0usize;
    let mut oi = 0usize;
    let mut ti = 0usize;

    let emit_unchanged = |up_to: usize,
                              base_pos: &mut usize,
                              ours_pos: &mut usize,
                              theirs_pos: &mut usize,
                              next_id: &mut usize,
                              regions: &mut Vec<MergeRegion>| {
        if up_to <= *base_pos {
            return;
        }
        let count = up_to - *base_pos;
        regions.push(MergeRegion {
            id: *next_id,
            kind: MergeRegionKind::Unchanged,
            left_change: SideChangeKind::None,
            right_change: SideChangeKind::None,
            base: *base_pos..(*base_pos + count),
            ours: *ours_pos..(*ours_pos + count),
            theirs: *theirs_pos..(*theirs_pos + count),
            result: 0..0,
            left_state: SideResolution::NotApplicable,
            right_state: SideResolution::NotApplicable,
            manually_edited: false,
        });
        *next_id += 1;
        *base_pos += count;
        *ours_pos += count;
        *theirs_pos += count;
    };

    while oi < ours_edits.len() || ti < theirs_edits.len() {
        let next_o = ours_edits.get(oi).map(|h| h.old.start).unwrap_or(usize::MAX);
        let next_t = theirs_edits.get(ti).map(|h| h.old.start).unwrap_or(usize::MAX);
        let cluster_start = next_o.min(next_t);

        emit_unchanged(
            cluster_start,
            &mut base_pos,
            &mut ours_pos,
            &mut theirs_pos,
            &mut next_id,
            &mut regions,
        );

        let mut cluster_end = cluster_start;
        let mut has_ours = false;
        let mut has_theirs = false;

        if oi < ours_edits.len() && ours_edits[oi].old.start == cluster_start {
            cluster_end = cluster_end.max(ours_edits[oi].old.end);
            has_ours = true;
            oi += 1;
        }
        if ti < theirs_edits.len() && theirs_edits[ti].old.start == cluster_start {
            cluster_end = cluster_end.max(theirs_edits[ti].old.end);
            has_theirs = true;
            ti += 1;
        }

        let mut expanded = true;
        while expanded {
            expanded = false;
            while oi < ours_edits.len() && ours_edits[oi].old.start <= cluster_end {
                cluster_end = cluster_end.max(ours_edits[oi].old.end);
                has_ours = true;
                oi += 1;
                expanded = true;
            }
            while ti < theirs_edits.len() && theirs_edits[ti].old.start <= cluster_end {
                cluster_end = cluster_end.max(theirs_edits[ti].old.end);
                has_theirs = true;
                ti += 1;
                expanded = true;
            }
        }

        let ours_end = if has_ours {
            let last = &ours_edits[oi - 1];
            (last.new.end + cluster_end.saturating_sub(last.old.end)).min(ours.len())
        } else {
            (ours_pos + (cluster_end - cluster_start)).min(ours.len())
        };
        let theirs_end = if has_theirs {
            let last = &theirs_edits[ti - 1];
            (last.new.end + cluster_end.saturating_sub(last.old.end)).min(theirs.len())
        } else {
            (theirs_pos + (cluster_end - cluster_start)).min(theirs.len())
        };

        let base_range = cluster_start..cluster_end.min(base.len());
        let ours_range = ours_pos..ours_end.max(ours_pos);
        let theirs_range = theirs_pos..theirs_end.max(theirs_pos);

        let left_change = classify_side_change(base_range.len(), ours_range.len(), has_ours);
        let right_change = classify_side_change(base_range.len(), theirs_range.len(), has_theirs);

        let (kind, left_state, right_state) = if has_ours && !has_theirs {
            (
                MergeRegionKind::OursOnly,
                SideResolution::Pending,
                SideResolution::NotApplicable,
            )
        } else if !has_ours && has_theirs {
            (
                MergeRegionKind::TheirsOnly,
                SideResolution::NotApplicable,
                SideResolution::Pending,
            )
        } else if ours[ours_range.clone()] == theirs[theirs_range.clone()] {
            (
                MergeRegionKind::BothIdentical,
                SideResolution::Accepted,
                SideResolution::Accepted,
            )
        } else {
            (
                MergeRegionKind::Conflict,
                SideResolution::Pending,
                SideResolution::Pending,
            )
        };

        regions.push(MergeRegion {
            id: next_id,
            kind,
            left_change,
            right_change,
            base: base_range,
            ours: ours_range,
            theirs: theirs_range,
            result: 0..0,
            left_state,
            right_state,
            manually_edited: false,
        });
        next_id += 1;

        base_pos = cluster_end.min(base.len());
        ours_pos = ours_end.max(ours_pos);
        theirs_pos = theirs_end.max(theirs_pos);
    }

    emit_unchanged(
        base.len(),
        &mut base_pos,
        &mut ours_pos,
        &mut theirs_pos,
        &mut next_id,
        &mut regions,
    );

    regions
}

fn classify_side_change(base_len: usize, side_len: usize, changed: bool) -> SideChangeKind {
    if !changed {
        return SideChangeKind::None;
    }
    if base_len == 0 && side_len > 0 {
        SideChangeKind::Added
    } else if base_len > 0 && side_len == 0 {
        SideChangeKind::Deleted
    } else {
        SideChangeKind::Modified
    }
}

fn reconcile_manual_edit(old_lines: &[String], new_lines: &[String], regions: &mut [MergeRegion]) {
    let min_len = old_lines.len().min(new_lines.len());
    let mut prefix = 0usize;
    while prefix < min_len && old_lines[prefix] == new_lines[prefix] {
        prefix += 1;
    }
    let mut suffix = 0usize;
    while suffix < (min_len - prefix)
        && old_lines[old_lines.len() - 1 - suffix] == new_lines[new_lines.len() - 1 - suffix]
    {
        suffix += 1;
    }

    let old_start = prefix;
    let old_end = old_lines.len() - suffix;
    let new_end = new_lines.len() - suffix;
    let delta = new_end as isize - old_end as isize;

    for r in regions.iter_mut() {
        let rr = r.result.clone();
        if rr.end < old_start || (rr.end == old_start && old_start < old_end) {
            continue;
        } else if rr.start > old_end || (rr.start == old_end && old_start < old_end) {
            let lo = (rr.start as isize + delta).max(0) as usize;
            let hi = (rr.end as isize + delta).max(lo as isize) as usize;
            r.result = lo..hi;
        } else {
            let lo = if rr.start < old_start {
                rr.start
            } else {
                rr.start.min(old_start)
            };
            let hi = (rr.end as isize + delta).max(lo as isize) as usize;
            r.result = lo..hi;
            if r.is_change_or_conflict() {
                r.manually_edited = true;
            }
        }
    }

    let mut cursor = 0usize;
    for r in regions.iter_mut() {
        let lo = r.result.start.min(new_lines.len()).max(cursor);
        let hi = r.result.end.min(new_lines.len()).max(lo);
        r.result = lo..hi;
        cursor = hi;
    }
}

fn split_lines(text: &str) -> Vec<String> {
    if text.is_empty() {
        return Vec::new();
    }
    let normalized = text.replace("\r\n", "\n").replace('\r', "\n");
    let mut lines: Vec<String> = normalized.split('\n').map(ToOwned::to_owned).collect();
    if lines.last().is_some_and(String::is_empty) {
        lines.pop();
    }
    lines
}

fn join_lines(lines: &[String], ending: &str, trailing: bool) -> String {
    if lines.is_empty() {
        return String::new();
    }
    let mut out = lines.join(ending);
    if trailing {
        out.push_str(ending);
    }
    out
}

fn detect_line_format(text: &str) -> (&'static str, bool) {
    let ending = if text.contains("\r\n") { "\r\n" } else { "\n" };
    let trailing = text.is_empty() || text.ends_with('\n') || text.ends_with('\r');
    (ending, trailing)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn three_way_auto_applies_non_conflicting_and_resolves_sequential_order() {
        let base = "a\nb\nc\nd\ne\n";
        let ours = "a_l\nb\nc_l\nd\ne\n";
        let theirs = "a\nb\nc_r\nd\ne_r\n";

        let mut view = ThreeWayMergeView::new(
            DocumentId(1),
            base,
            ours,
            theirs,
            "example.rs",
            "Yours".into(),
            "Result".into(),
            "Theirs".into(),
            true,
        );
        assert_eq!(view.total_conflicts(), 1);
        assert_eq!(view.unresolved_conflicts(), 1);
        assert_eq!(view.unapplied_non_conflicting(), 0);
        assert_eq!(view.center_text(), "a_l\nb\nc\nd\ne_r\n");

        let cid = view.regions.iter().find(|r| r.is_conflict()).unwrap().id;
        assert!(view.accept_left(cid));
        assert_eq!(view.unresolved_conflicts(), 1);
        assert_eq!(view.center_text(), "a_l\nb\nc_l\nd\ne_r\n");

        assert!(view.accept_right(cid));
        assert_eq!(view.unresolved_conflicts(), 0);
        assert_eq!(view.center_text(), "a_l\nb\nc_l\nc_r\nd\ne_r\n");

        assert!(view.undo());
        assert_eq!(view.unresolved_conflicts(), 1);
        assert_eq!(view.center_text(), "a_l\nb\nc_l\nd\ne_r\n");

        assert!(view.redo());
        assert_eq!(view.unresolved_conflicts(), 0);
        assert_eq!(view.center_text(), "a_l\nb\nc_l\nc_r\nd\ne_r\n");
    }

    #[test]
    fn three_way_reset_to_base_and_apply_non_conflicting() {
        let mut view = ThreeWayMergeView::new(
            DocumentId(2),
            "1\n2\n3\n",
            "1_l\n2\n3\n",
            "1\n2\n3_r\n",
            "test.swift",
            "L".into(),
            "C".into(),
            "R".into(),
            false,
        );
        assert_eq!(view.total_conflicts(), 0);
        assert_eq!(view.unapplied_non_conflicting(), 2);
        assert_eq!(view.center_text(), "1\n2\n3\n");
        assert_eq!(view.apply_all_non_conflicting(), 2);
        assert_eq!(view.center_text(), "1_l\n2\n3_r\n");
    }

    #[test]
    fn winc_embed_renders_three_panes_and_handles_gutter_click() {
        let mut embed = crate::WincEmbed::new(1200.0, 600.0, 2.0, true, 13.0).unwrap();
        assert!(embed.open_merge(
            Some(b"a\nbase\nb\n"),
            Some(b"a\nours\nb\n"),
            Some(b"a\ntheirs\nb\n"),
            "demo.swift",
            "Local Changes (Yours)",
            "Merge Result",
            "Incoming Changes (Theirs)",
            true,
        ));
        assert!(crate::render::render_embed(&mut embed));
        let st = embed.merge_status();
        assert!(st.is_active);
        assert_eq!(st.total_conflicts, 1);
        assert_eq!(st.unresolved_conflicts, 1);

        // Locate the rendered `»` (AcceptLeft) button and click it via Winc mouse input.
        let accept_left_rect = match &embed.content {
            crate::ContentMode::Merge(m) => m
                .hit_buttons
                .iter()
                .find(|h| matches!(h.action, MergeGutterAction::AcceptLeft(_)))
                .map(|h| h.rect)
                .expect("AcceptLeft button should be rendered in left ribbon"),
            _ => panic!("expected merge mode"),
        };
        let cx = accept_left_rect.x + accept_left_rect.w * 0.5;
        let cy = accept_left_rect.y + accept_left_rect.h * 0.5;
        embed.handle_mouse_move(cx, cy);
        assert_eq!(embed.cursor_kind, crate::WincCursorKind::PointingHand);
        embed.handle_mouse_down(cx, cy, 1, false);
        assert!(crate::render::render_embed(&mut embed));

        let ignore_right_rect = match &embed.content {
            crate::ContentMode::Merge(m) => m
                .hit_buttons
                .iter()
                .find(|h| matches!(h.action, MergeGutterAction::IgnoreRight(_)))
                .map(|h| h.rect)
                .expect("IgnoreRight button should be rendered in right ribbon"),
            _ => panic!("expected merge mode"),
        };
        embed.handle_mouse_down(
            ignore_right_rect.x + ignore_right_rect.w * 0.5,
            ignore_right_rect.y + ignore_right_rect.h * 0.5,
            1,
            false,
        );
        assert_eq!(embed.merge_status().unresolved_conflicts, 0);
        if let crate::ContentMode::Merge(m) = &embed.content {
            assert_eq!(m.center_text(), "a\nours\nb\n");
        }
    }
}
