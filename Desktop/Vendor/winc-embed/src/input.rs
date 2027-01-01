//! Keyboard, mouse, IME, clipboard, and scrolling input handling for `WincEmbed`.

use winc_core::transform::{Case, JsonLayout};
use winc_core::wrap::breaks as compute_wrap_breaks;
use winc_core::{Lines, Selection, movement};
use winc_editor::diff_view::{DiffView, LEFT, RIGHT, SideRow};
use winc_editor::{Command, FoldCommand, links};

use crate::preview::{PendingAction, PreviewState, WincActionKind, WincCursorKind, WincPreviewMode};
use crate::render::{
    LayoutMetrics, SCROLLBAR_HIT_W, TEXT_PAD, col_x, compute_sticky_lines, diff_max_scroll_x,
    diff_side_line_chars, doc_line_chars, file_layout_with_options, file_max_scroll_x,
    inline_diff_layout, scrollbar_thumb, side_by_side_layout, split_divider_x, x_to_col,
};
use crate::{ContentMode, DiffLayout, DragState, WincCommand, WincEmbed};

impl WincEmbed {
    /// Executes an editing or navigation command on the active document (or editable diff right side).
    pub fn handle_command(&mut self, cmd: WincCommand, extend: bool, word: bool) {
        let page_lines = self.last_metrics.visible_rows().floor().max(1.0) as usize;
        let tab_width = self.tab_width;

        // Multi-cursor & code-folding commands operate directly on `Document`.
        match cmd {
            WincCommand::AddNextOccurrence
            | WincCommand::SelectAllOccurrences
            | WincCommand::AddCursorAbove
            | WincCommand::AddCursorBelow
            | WincCommand::CollapseCursors
            | WincCommand::Fold
            | WincCommand::Unfold
            | WincCommand::ToggleFold
            | WincCommand::FoldAll
            | WincCommand::UnfoldAll => {
                let mut changed = false;
                match &mut self.content {
                    ContentMode::File {
                        doc, preview_mode, ..
                    } if *preview_mode != WincPreviewMode::Preview => {
                        changed = run_doc_special_command(doc, cmd, tab_width);
                    }
                    ContentMode::Diff {
                        right_doc: Some(doc),
                        active_side,
                        ..
                    } if *active_side == RIGHT => {
                        changed = run_doc_special_command(doc, cmd, tab_width);
                    }
                    _ => {}
                }
                if changed {
                    self.sync_word_wrap();
                    self.ensure_caret_visible();
                }
                return;
            }
            _ => {}
        }

        let winc_cmd = match cmd {
            WincCommand::MoveLeft => Command::MoveLeft { word, extend },
            WincCommand::MoveRight => Command::MoveRight { word, extend },
            WincCommand::MoveUp => Command::MoveUp { extend },
            WincCommand::MoveDown => Command::MoveDown { extend },
            WincCommand::LineStart => Command::LineStart { extend },
            WincCommand::LineEnd => Command::LineEnd { extend },
            WincCommand::DocStart => Command::DocStart { extend },
            WincCommand::DocEnd => Command::DocEnd { extend },
            WincCommand::PageUp => Command::PageUp { extend },
            WincCommand::PageDown => Command::PageDown { extend },
            WincCommand::SelectAll => Command::SelectAll,
            WincCommand::Newline => Command::Newline,
            WincCommand::Backspace => Command::Backspace { word },
            WincCommand::Delete => Command::Delete { word },
            WincCommand::DeleteToLineStart => Command::DeleteToLineStart,
            WincCommand::DeleteToLineEnd => Command::DeleteToLineEnd,
            WincCommand::Indent => Command::Indent,
            WincCommand::Outdent => Command::Outdent,
            WincCommand::Undo => Command::Undo,
            WincCommand::Redo => Command::Redo,
            WincCommand::ToggleComment => Command::ToggleComment,
            WincCommand::DeleteLine => Command::DeleteLine,
            WincCommand::MoveLineUp => Command::MoveLines { down: false },
            WincCommand::MoveLineDown => Command::MoveLines { down: true },
            WincCommand::CopyLineUp => Command::CopyLines { down: false },
            WincCommand::CopyLineDown => Command::CopyLines { down: true },
            WincCommand::JoinLines => Command::JoinLines,
            WincCommand::TrimTrailingWhitespace => Command::TrimTrailingWhitespace,
            WincCommand::CaseUpper => Command::ChangeCase(Case::Upper),
            WincCommand::CaseLower => Command::ChangeCase(Case::Lower),
            WincCommand::JumpToBracket => Command::JumpToBracket,
            WincCommand::ExpandSelection => Command::ExpandSelection,
            WincCommand::ShrinkSelection => Command::ShrinkSelection,
            WincCommand::FormatJsonPretty => Command::ReformatJson(JsonLayout::Pretty),
            WincCommand::FormatJsonCompact => Command::ReformatJson(JsonLayout::Compact),
            WincCommand::AddNextOccurrence
            | WincCommand::SelectAllOccurrences
            | WincCommand::AddCursorAbove
            | WincCommand::AddCursorBelow
            | WincCommand::CollapseCursors
            | WincCommand::Fold
            | WincCommand::Unfold
            | WincCommand::ToggleFold
            | WincCommand::FoldAll
            | WincCommand::UnfoldAll => unreachable!(),
        };

        let is_edit = winc_cmd.is_edit();
        match &mut self.content {
            ContentMode::Empty => {}
            ContentMode::PreviewOnly { preview, .. } => {
                if matches!(winc_cmd, Command::SelectAll)
                    && let PreviewState::Markdown(md) = preview
                {
                    md.select_all();
                }
            }
            ContentMode::Conversation(conv) => {
                if matches!(winc_cmd, Command::SelectAll) {
                    conv.select_all();
                }
            }
            ContentMode::File {
                doc,
                preview,
                preview_mode,
                ..
            } => {
                if *preview_mode == WincPreviewMode::Preview {
                    if matches!(winc_cmd, Command::SelectAll)
                        && let Some(PreviewState::Markdown(md)) = preview.as_mut()
                    {
                        md.select_all();
                    }
                    return;
                }
                doc.execute(winc_cmd, page_lines, tab_width);
                if is_edit {
                    self.refresh_search_if_active();
                }
                self.ensure_caret_visible();
            }
            ContentMode::Diff {
                view,
                right_doc,
                active_side,
                read_selection,
                ..
            } => {
                // Handle SelectAll on the read-only left side too
                if matches!(winc_cmd, Command::SelectAll) && (*active_side == LEFT || right_doc.is_none()) {
                    let side = if right_doc.is_none() { *active_side } else { LEFT };
                    let end = view.side(side).text.end_pos();
                    *read_selection = Some((side, Selection::new(0, end)));
                    return;
                }
                if let Some(doc) = right_doc.as_mut() {
                    if *active_side != RIGHT && is_edit {
                        *active_side = RIGHT;
                        *read_selection = None;
                    }
                    if *active_side == RIGHT {
                        let rev_before = doc.revision;
                        doc.execute(winc_cmd, page_lines, tab_width);
                        if doc.revision != rev_before
                            && let Some(rope) = doc.text().rope()
                        {
                            view.set_new_text(rope.clone());
                            self.refresh_search_if_active();
                        }
                        self.ensure_caret_visible();
                    }
                }
            }
            ContentMode::Merge(merge) => {
                if matches!(winc_cmd, Command::Undo) {
                    merge.undo();
                    return;
                }
                if matches!(winc_cmd, Command::Redo) {
                    merge.redo();
                    return;
                }
                if matches!(winc_cmd, Command::SelectAll) && merge.active_pane != 1 {
                    let end = if merge.active_pane == 0 {
                        merge.ours.text.end_pos()
                    } else {
                        merge.theirs.text.end_pos()
                    };
                    merge.read_selection = Some((merge.active_pane, Selection::new(0, end)));
                    return;
                }
                if merge.active_pane != 1 && is_edit {
                    merge.active_pane = 1;
                    merge.read_selection = None;
                }
                if merge.active_pane == 1 {
                    merge.center_doc.execute(winc_cmd, page_lines, tab_width);
                    merge.sync_from_center_doc_if_edited();
                    self.ensure_caret_visible();
                }
            }
        }
    }
    pub fn handle_insert_text(&mut self, text: &str) {
        if text.is_empty() {
            return;
        }
        self.preedit.clear();
        let page_lines = self.last_metrics.visible_rows().floor().max(1.0) as usize;
        let tab_width = self.tab_width;

        match &mut self.content {
            ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => {}
            ContentMode::File {
                doc, preview_mode, ..
            } => {
                if *preview_mode == WincPreviewMode::Preview {
                    return;
                }
                doc.execute(Command::Insert(text.to_owned()), page_lines, tab_width);
                self.refresh_search_if_active();
                self.ensure_caret_visible();
            }
            ContentMode::Diff {
                view,
                right_doc,
                active_side,
                read_selection,
                ..
            } => {
                if let Some(doc) = right_doc.as_mut() {
                    *active_side = RIGHT;
                    *read_selection = None;
                    let rev_before = doc.revision;
                    doc.execute(Command::Insert(text.to_owned()), page_lines, tab_width);
                    if doc.revision != rev_before
                        && let Some(rope) = doc.text().rope()
                    {
                        view.set_new_text(rope.clone());
                        self.refresh_search_if_active();
                    }
                    self.ensure_caret_visible();
                }
            }
            ContentMode::Merge(merge) => {
                merge.active_pane = 1;
                merge.read_selection = None;
                merge
                    .center_doc
                    .execute(Command::Insert(text.to_owned()), page_lines, tab_width);
                merge.sync_from_center_doc_if_edited();
                self.ensure_caret_visible();
            }
        }
    }

    /// Pastes UTF-8 text into the editable document.
    pub fn handle_paste(&mut self, text: &str) {
        if text.is_empty() {
            return;
        }
        self.preedit.clear();
        let page_lines = self.last_metrics.visible_rows().floor().max(1.0) as usize;
        let tab_width = self.tab_width;

        match &mut self.content {
            ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => {}
            ContentMode::File {
                doc, preview_mode, ..
            } => {
                if *preview_mode == WincPreviewMode::Preview {
                    return;
                }
                doc.execute(Command::Paste(text.to_owned()), page_lines, tab_width);
                self.refresh_search_if_active();
                self.ensure_caret_visible();
            }
            ContentMode::Diff {
                view,
                right_doc,
                active_side,
                read_selection,
                ..
            } => {
                if let Some(doc) = right_doc.as_mut() {
                    *active_side = RIGHT;
                    *read_selection = None;
                    let rev_before = doc.revision;
                    doc.execute(Command::Paste(text.to_owned()), page_lines, tab_width);
                    if doc.revision != rev_before
                        && let Some(rope) = doc.text().rope()
                    {
                        view.set_new_text(rope.clone());
                        self.refresh_search_if_active();
                    }
                    self.ensure_caret_visible();
                }
            }
            ContentMode::Merge(merge) => {
                merge.active_pane = 1;
                merge.read_selection = None;
                merge
                    .center_doc
                    .execute(Command::Paste(text.to_owned()), page_lines, tab_width);
                merge.sync_from_center_doc_if_edited();
                self.ensure_caret_visible();
            }
        }
    }

    /// Clears the active text selection without moving the caret.
    pub fn clear_selection(&mut self) {
        self.preedit.clear();
        match &mut self.content {
            ContentMode::Empty => {}
            ContentMode::PreviewOnly { preview, .. } => {
                if let PreviewState::Markdown(md) = preview {
                    md.clear_selection();
                }
            }
            ContentMode::File { doc, preview, .. } => {
                doc.selection = Selection::point(doc.selection.head);
                if let Some(PreviewState::Markdown(md)) = preview.as_mut() {
                    md.clear_selection();
                }
            }
            ContentMode::Diff {
                right_doc,
                read_selection,
                ..
            } => {
                if let Some(doc) = right_doc.as_mut() {
                    doc.selection = Selection::point(doc.selection.head);
                }
                *read_selection = None;
            }
            ContentMode::Merge(merge) => {
                merge.center_doc.selection = Selection::point(merge.center_doc.selection.head);
                merge.read_selection = None;
            }
            ContentMode::Conversation(conv) => {
                conv.clear_selection();
            }
        }
    }

    /// Copies the current selection (works for editable files, previews, and read-only diff panes).
    pub fn copy_selection(&self) -> Option<String> {
        match &self.content {
            ContentMode::Empty => None,
            ContentMode::PreviewOnly { preview, .. } => match preview {
                PreviewState::Markdown(md) => md.selected_text(),
                _ => None,
            },
            ContentMode::Conversation(conv) => conv.selected_text(),
            ContentMode::File {
                doc,
                preview,
                preview_mode,
                ..
            } => {
                if *preview_mode == WincPreviewMode::Preview {
                    if let Some(PreviewState::Markdown(md)) = preview.as_ref() {
                        return md.selected_text();
                    }
                    return None;
                }
                if !doc.selection.is_empty() {
                    let r = doc.selection.range();
                    return doc.text_range(r.start, r.end);
                }
                if *preview_mode == WincPreviewMode::Split
                    && let Some(PreviewState::Markdown(md)) = preview.as_ref()
                {
                    return md.selected_text();
                }
                None
            }
            ContentMode::Diff {
                view,
                right_doc,
                active_side,
                read_selection,
                ..
            } => {
                if *active_side == RIGHT
                    && let Some(doc) = right_doc.as_ref()
                    && !doc.selection.is_empty()
                {
                    let r = doc.selection.range();
                    return doc.text_range(r.start, r.end);
                }
                if let Some((side, sel)) = read_selection
                    && !sel.is_empty()
                {
                    let r = sel.range();
                    return Some(view.side(*side).text.substring(r.start, r.end));
                }
                if let Some(doc) = right_doc.as_ref()
                    && !doc.selection.is_empty()
                {
                    let r = doc.selection.range();
                    return doc.text_range(r.start, r.end);
                }
                None
            }
            ContentMode::Merge(merge) => {
                if merge.active_pane == 1 && !merge.center_doc.selection.is_empty() {
                    let r = merge.center_doc.selection.range();
                    return merge.center_doc.text_range(r.start, r.end);
                }
                if let Some((pane, sel)) = merge.read_selection
                    && !sel.is_empty()
                {
                    let r = sel.range();
                    let text = if pane == 0 {
                        &merge.ours.text
                    } else {
                        &merge.theirs.text
                    };
                    return Some(text.substring(r.start, r.end));
                }
                if !merge.center_doc.selection.is_empty() {
                    let r = merge.center_doc.selection.range();
                    return merge.center_doc.text_range(r.start, r.end);
                }
                None
            }
        }
    }

    /// Cuts the current selection if the active side is editable.
    pub fn cut_selection(&mut self) -> Option<String> {
        let copied = self.copy_selection()?;
        let can_edit = match &self.content {
            ContentMode::File {
                doc, preview_mode, ..
            } => {
                *preview_mode != WincPreviewMode::Preview
                    && !doc.readonly
                    && !doc.selection.is_empty()
            }
            ContentMode::Diff {
                right_doc,
                active_side,
                ..
            } => {
                *active_side == RIGHT
                    && right_doc
                        .as_ref()
                        .is_some_and(|d| !d.readonly && !d.selection.is_empty())
            }
            ContentMode::Merge(merge) => {
                merge.active_pane == 1 && !merge.center_doc.selection.is_empty()
            }
            ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => false,
        };
        if can_edit {
            self.handle_command(WincCommand::Backspace, false, false);
        }
        Some(copied)
    }

    /// Updates pointer hover position and computes the requested mouse cursor shape.
    pub fn handle_mouse_move(&mut self, x: f32, y: f32) {
        self.handle_mouse_move_with_mods(x, y, false);
    }

    pub fn handle_mouse_move_with_mods(&mut self, x: f32, y: f32, cmd: bool) {
        self.mouse_pos = Some((x, y));
        self.cmd_modifier = cmd;
        self.hovered_link = None;
        self.hovered_blame_commit = None;
        let lm = self.last_metrics;
        let tab_width = self.tab_width;
        let wrap_cols = self.file_wrap_cols();
        let minimap = self.minimap;
        let sticky_scroll = self.sticky_scroll;
        let show_blame = self.show_blame_gutter();
        let blame_ref = self.blame.as_ref();

        self.cursor_kind = match &mut self.content {
            ContentMode::Empty => WincCursorKind::Arrow,
            ContentMode::PreviewOnly { preview, .. } => preview_cursor(preview, x, y),
            ContentMode::Conversation(conv) => conv.cursor_at(x, y),
            ContentMode::File {
                doc,
                preview,
                preview_mode,
                split_ratio,
                ..
            } => match (*preview_mode, preview.as_ref()) {
                (WincPreviewMode::Preview, Some(prev)) => preview_cursor(prev, x, y),
                (WincPreviewMode::Split, Some(prev)) if self.width >= 360.0 => {
                    let div_x = split_divider_x(self.width, *split_ratio);
                    if (x - div_x).abs() <= 4.0 {
                        WincCursorKind::ResizeLeftRight
                    } else if x > div_x {
                        preview_cursor(prev, x, y)
                    } else {
                        let pane_lm = LayoutMetrics { width: div_x, ..lm };
                        let (cur, link, blame_idx) = file_hover_cursor(
                            doc, x, y, pane_lm, tab_width, wrap_cols, minimap, sticky_scroll,
                            show_blame, blame_ref, cmd,
                        );
                        self.hovered_link = link;
                        self.hovered_blame_commit = blame_idx;
                        cur
                    }
                }
                _ => {
                    let (cur, link, blame_idx) = file_hover_cursor(
                        doc, x, y, lm, tab_width, wrap_cols, minimap, sticky_scroll,
                        show_blame, blame_ref, cmd,
                    );
                    self.hovered_link = link;
                    self.hovered_blame_commit = blame_idx;
                    cur
                }
            },
            ContentMode::Diff { .. } => WincCursorKind::IBeam,
            ContentMode::Merge(merge) => {
                if merge.hit_buttons.iter().any(|h| h.rect.contains(x, y)) {
                    WincCursorKind::PointingHand
                } else if y < crate::merge::MERGE_HEADER_H {
                    WincCursorKind::Arrow
                } else {
                    let layout = merge.layout(self.last_metrics);
                    if layout.left_ribbon.contains(x, y) || layout.right_ribbon.contains(x, y) {
                        WincCursorKind::Arrow
                    } else {
                        WincCursorKind::IBeam
                    }
                }
            }
        };
    }

    /// Handles mouse press in logical coordinates (top-left origin).
    pub fn handle_mouse_down(&mut self, x: f32, y: f32, click_count: u32, shift: bool) {
        self.handle_mouse_down_with_mods(x, y, click_count, shift, false, false);
    }

    pub fn handle_mouse_down_with_mods(
        &mut self,
        x: f32,
        y: f32,
        click_count: u32,
        shift: bool,
        alt: bool,
        cmd: bool,
    ) {
        self.mouse_pos = Some((x, y));
        self.cmd_modifier = cmd;
        self.preedit.clear();
        self.drag = DragState::None;

        // Check preview-only & split-divider / preview-pane hits first.
        match &mut self.content {
            ContentMode::PreviewOnly { preview, .. } => {
                if let Some(action) = preview_mouse_down(preview, x, y, shift, click_count).1 {
                    self.pending_actions.push(action);
                }
                self.drag = DragState::Preview;
                return;
            }
            ContentMode::Conversation(conv) => {
                if let Some(action) = conv.mouse_down(x, y, shift, click_count) {
                    self.pending_actions.push(action);
                }
                self.drag = DragState::Preview;
                return;
            }
            ContentMode::File {
                doc,
                preview,
                preview_mode,
                split_ratio,
                ..
            } => {
                if *preview_mode == WincPreviewMode::Preview
                    && let Some(prev) = preview.as_mut()
                {
                    let (toggle_off, action) = preview_mouse_down(prev, x, y, shift, click_count);
                    if let Some(byte_off) = toggle_off {
                        toggle_markdown_checkbox(doc, byte_off);
                    }
                    if let Some(act) = action {
                        self.pending_actions.push(act);
                    }
                    self.drag = DragState::Preview;
                    return;
                }
                if *preview_mode == WincPreviewMode::Split
                    && preview.is_some()
                    && self.width >= 360.0
                {
                    let div_x = split_divider_x(self.width, *split_ratio);
                    if (x - div_x).abs() <= 4.0 {
                        self.drag = DragState::SplitDivider;
                        return;
                    }
                    if x > div_x {
                        if let Some(prev) = preview.as_mut() {
                            let (toggle_off, action) =
                                preview_mouse_down(prev, x, y, shift, click_count);
                            if let Some(byte_off) = toggle_off {
                                toggle_markdown_checkbox(doc, byte_off);
                            }
                            if let Some(act) = action {
                                self.pending_actions.push(act);
                            }
                        }
                        self.drag = DragState::Preview;
                        return;
                    }
                }
            }
            _ => {}
        }

        // Check vertical scrollbar for source / diff views.
        let (total_rows, current_scroll) = self.scroll_bounds();
        let visible_rows = self.last_metrics.visible_rows();
        let sb_right = match &self.content {
            ContentMode::File {
                doc,
                preview: Some(_),
                preview_mode: WincPreviewMode::Split,
                split_ratio,
                ..
            } if self.width >= 360.0 => {
                let pane_w = split_divider_x(self.width, *split_ratio);
                let pane_lm = LayoutMetrics {
                    width: pane_w,
                    ..self.last_metrics
                };
                file_layout_with_options(
                    pane_lm,
                    doc.text().line_count().max(1),
                    self.minimap,
                    self.show_blame_gutter(),
                )
                .minimap
                .map_or(pane_w, |m| m.x)
            }
            ContentMode::File { doc, .. } => {
                file_layout_with_options(
                    self.last_metrics,
                    doc.text().line_count().max(1),
                    self.minimap,
                    self.show_blame_gutter(),
                )
                .minimap
                .map_or(self.width, |m| m.x)
            }
            _ => self.width,
        };
        if x >= sb_right - SCROLLBAR_HIT_W
            && x <= sb_right
            && let Some((thumb_y, thumb_h)) =
                scrollbar_thumb(self.height, current_scroll, total_rows, visible_rows)
        {
            if y >= thumb_y && y <= thumb_y + thumb_h {
                self.drag = DragState::Scrollbar {
                    grab_offset: y - thumb_y,
                };
            } else {
                self.set_scroll_from_track_y(y - thumb_h * 0.5, thumb_h);
                self.drag = DragState::Scrollbar {
                    grab_offset: thumb_h * 0.5,
                };
            }
            return;
        }

        let lm = self.last_metrics;
        let tab_width = self.tab_width;
        let wrap_cols = self.file_wrap_cols();
        let minimap_enabled = self.minimap;
        let sticky_enabled = self.sticky_scroll;
        let show_blame = self.show_blame_gutter();

        match &mut self.content {
            ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => {}
            ContentMode::File {
                doc,
                preview,
                preview_mode,
                split_ratio,
                ..
            } => {
                let pane_lm = if *preview_mode == WincPreviewMode::Split
                    && preview.is_some()
                    && lm.width >= 360.0
                {
                    LayoutMetrics {
                        width: split_divider_x(lm.width, *split_ratio),
                        ..lm
                    }
                } else {
                    lm
                };
                let line_count = doc.text().line_count().max(1);
                let layout = file_layout_with_options(pane_lm, line_count, minimap_enabled, show_blame);

                // 0. Git Blame gutter click -> emit commit info action for Swift popover
                if let Some(bg) = layout.blame_gutter
                    && bg.contains(x, y)
                    && let Some(bl) = self.blame.as_ref()
                {
                    let total_rows = doc.folds().row_count(line_count).max(1);
                    let row = ((doc.scroll_line + (y / pane_lm.line_height) as f64)
                        .floor()
                        .max(0.0) as usize)
                        .min(total_rows - 1);
                    let (line_idx, _) = doc.folds().line_and_part(row);
                    if let Some(&cidx) = bl.lines.get(line_idx)
                        && let Some(commit) = bl.commits.get(cidx as usize)
                        && !commit.uncommitted
                    {
                        self.pending_actions.push(PendingAction {
                            kind: WincActionKind::BlameClick,
                            payload: format!(
                                "{}\t{}\t{}\t{}",
                                commit.oid, commit.author, commit.time, commit.summary
                            ),
                        });
                    }
                    return;
                }

                // 1. Minimap click -> jump scroll proportionally & start minimap drag
                if let Some(mm) = layout.minimap
                    && mm.contains(x, y)
                {
                    let total_rows = doc.folds().row_count(line_count).max(1) as f64;
                    let frac = ((y - mm.y) / mm.h.max(1.0)).clamp(0.0, 1.0) as f64;
                    let max_y = (total_rows - visible_rows).max(0.0);
                    doc.scroll_line = (frac * max_y).clamp(0.0, max_y);
                    self.drag = DragState::Minimap;
                    return;
                }

                // 2. Sticky Scroll header click -> jump directly to that enclosing scope line
                if sticky_enabled && doc.scroll_line >= 1.0 && !doc.is_large() {
                    let first_row = doc.scroll_line.floor().max(0.0) as usize;
                    let first_line = doc.folds().line_of_row(first_row);
                    let sticky = compute_sticky_lines(doc, first_line, first_row, tab_width);
                    let sticky_h = sticky.len() as f32 * pane_lm.line_height;
                    if !sticky.is_empty() && y >= 0.0 && y < sticky_h && x <= layout.text.right() {
                        let idx = ((y / pane_lm.line_height).floor() as usize).min(sticky.len() - 1);
                        let target_line = sticky[idx];
                        doc.scroll_line = doc.folds().row_of(target_line) as f64;
                        return;
                    }
                }

                // 3. Gutter fold-chevron click -> toggle fold on that logical line
                if layout.fold_gutter.contains(x, y) && doc.can_fold() {
                    let total_rows = doc.folds().row_count(line_count).max(1);
                    let row = ((doc.scroll_line + (y / pane_lm.line_height) as f64)
                        .floor()
                        .max(0.0) as usize)
                        .min(total_rows - 1);
                    let (line_idx, part) = doc.folds().line_and_part(row);
                    if part == 0 && doc.toggle_fold_at(line_idx, tab_width) {
                        self.sync_word_wrap();
                        return;
                    }
                }

                // 4. Click on inline `…` fold pill on a collapsed line -> unfold it
                let (hit_line, hit_col, pos) =
                    hit_test_doc_detailed(doc, x, y, layout.text.x, pane_lm, tab_width, wrap_cols);
                if doc.folds().is_collapsed(hit_line) {
                    let line_len = doc.text().line_len(hit_line);
                    if hit_col >= line_len && click_count == 1 {
                        let chars = doc_line_chars(doc, hit_line);
                        let scroll_x = if wrap_cols.is_some() { 0.0 } else { doc.scroll_x };
                        let end_x = layout.text.x + TEXT_PAD - scroll_x
                            + col_x(&chars, chars.len(), tab_width, pane_lm.cell);
                        if x >= end_x + 2.0 && x <= end_x + pane_lm.cell * 4.5 {
                            doc.unfold_at(hit_line);
                            self.sync_word_wrap();
                            return;
                        }
                    }
                }

                // 5. Cmd+Click on a URL or relative file link -> emit host open action
                if cmd && click_count == 1 {
                    if let Some(action) = resolve_source_link_action(doc, hit_line, hit_col) {
                        self.pending_actions.push(action);
                        return;
                    }
                }

                // 6. Alt+Click -> toggle an extra cursor (multi-cursor editing)
                if alt && click_count == 1 {
                    doc.toggle_cursor(pos);
                    return;
                }

                if !shift {
                    doc.collapse_selections();
                }
                let anchor = if shift { doc.selection.anchor } else { pos };
                let sel = selection_for_clicks(doc.text(), anchor, pos, click_count);
                doc.selection = sel;
                self.drag = DragState::Text {
                    side: RIGHT,
                    anchor: sel.anchor,
                    click_count,
                };
            }
            ContentMode::Diff {
                view,
                right_doc,
                layout,
                active_side,
                read_selection,
                scroll_line,
                scroll_x,
            } => {
                match *layout {
                    DiffLayout::SideBySide => {
                        let sbs = side_by_side_layout(
                            lm,
                            view.old.text.line_count().max(1),
                            view.new.text.line_count().max(1),
                        );
                        let side = if x < sbs.ribbon.x { LEFT } else { RIGHT };
                        let text_x = if side == LEFT {
                            sbs.left_text.x
                        } else {
                            sbs.right_text.x
                        };
                        let side_scroll = view.side_scroll(side, *scroll_line, visible_rows).max(0.0);
                        let row_idx = ((side_scroll + (y / lm.line_height) as f64).floor().max(0.0)) as usize;

                        if let Some(SideRow::Fold { gap, lines }) = view.rows[side].get(row_idx).cloned() {
                            let fold_screen_row = row_idx as f64 - side_scroll;
                            expand_diff_fold_preserving_scroll(
                                view,
                                DiffLayout::SideBySide,
                                side,
                                gap,
                                lines,
                                fold_screen_row,
                                visible_rows,
                                scroll_line,
                            );
                            let max_x = diff_max_scroll_x(view, *layout, *scroll_line, lm, tab_width);
                            *scroll_x = scroll_x.clamp(0.0, max_x);
                            return;
                        }

                        if let Some(pos) = hit_test_diff_side(view, side, row_idx, x, text_x, *scroll_x, lm, tab_width) {
                            *active_side = side;
                            if side == RIGHT
                                && let Some(doc) = right_doc.as_mut()
                            {
                                *read_selection = None;
                                let anchor = if shift { doc.selection.anchor } else { pos };
                                let sel = selection_for_clicks(doc.text(), anchor, pos, click_count);
                                doc.selection = sel;
                                self.drag = DragState::Text {
                                    side: RIGHT,
                                    anchor: sel.anchor,
                                    click_count,
                                };
                            } else {
                                let prev_anchor = read_selection
                                    .filter(|(s, _)| *s == side)
                                    .map(|(_, sel)| sel.anchor);
                                let anchor = if shift { prev_anchor.unwrap_or(pos) } else { pos };
                                let sel = selection_for_clicks(&view.side(side).text, anchor, pos, click_count);
                                *read_selection = Some((side, sel));
                                self.drag = DragState::Text {
                                    side,
                                    anchor: sel.anchor,
                                    click_count,
                                };
                            }
                        }
                    }
                    DiffLayout::Inline => {
                        let il = inline_diff_layout(
                            lm,
                            view.old.text.line_count().max(1),
                            view.new.text.line_count().max(1),
                        );
                        let disp_row = ((*scroll_line + (y / lm.line_height) as f64).floor().max(0.0)) as usize;
                        let Some((side, side_row_idx)) = view.unified_row(disp_row) else {
                            return;
                        };
                        if let Some(SideRow::Fold { gap, lines }) = view.rows[side].get(side_row_idx).cloned() {
                            let fold_screen_row = disp_row as f64 - *scroll_line;
                            expand_diff_fold_preserving_scroll(
                                view,
                                DiffLayout::Inline,
                                side,
                                gap,
                                lines,
                                fold_screen_row,
                                visible_rows,
                                scroll_line,
                            );
                            let max_x = diff_max_scroll_x(view, *layout, *scroll_line, lm, tab_width);
                            *scroll_x = scroll_x.clamp(0.0, max_x);
                            return;
                        }
                        if let Some(pos) = hit_test_diff_side(
                            view,
                            side,
                            side_row_idx,
                            x,
                            il.text.x - TEXT_PAD + 4.0,
                            *scroll_x,
                            lm,
                            tab_width,
                        ) {
                            *active_side = side;
                            if side == RIGHT
                                && let Some(doc) = right_doc.as_mut()
                            {
                                *read_selection = None;
                                let anchor = if shift { doc.selection.anchor } else { pos };
                                let sel = selection_for_clicks(doc.text(), anchor, pos, click_count);
                                doc.selection = sel;
                                self.drag = DragState::Text {
                                    side: RIGHT,
                                    anchor: sel.anchor,
                                    click_count,
                                };
                            } else {
                                let prev_anchor = read_selection
                                    .filter(|(s, _)| *s == side)
                                    .map(|(_, sel)| sel.anchor);
                                let anchor = if shift { prev_anchor.unwrap_or(pos) } else { pos };
                                let sel = selection_for_clicks(&view.side(side).text, anchor, pos, click_count);
                                *read_selection = Some((side, sel));
                                self.drag = DragState::Text {
                                    side,
                                    anchor: sel.anchor,
                                    click_count,
                                };
                            }
                        }
                    }
                }
            }
            ContentMode::Merge(merge) => {
                // 1. Check clickable >> / << / × buttons inside connector ribbons first.
                if let Some(hit) = merge.hit_buttons.iter().find(|h| h.rect.contains(x, y)).copied() {
                    match hit.action {
                        crate::merge::MergeGutterAction::AcceptLeft(id) => {
                            merge.accept_left(id);
                        }
                        crate::merge::MergeGutterAction::IgnoreLeft(id) => {
                            merge.ignore_left(id);
                        }
                        crate::merge::MergeGutterAction::AcceptRight(id) => {
                            merge.accept_right(id);
                        }
                        crate::merge::MergeGutterAction::IgnoreRight(id) => {
                            merge.ignore_right(id);
                        }
                    }
                    return;
                }
                // 2. Check clicking a ribbon band to focus its region.
                if let Some(r_hit) = merge
                    .hit_ribbons
                    .iter()
                    .find(|h| h.ribbon_rect.contains(x, y) && y >= h.min_y - 2.0 && y <= h.max_y + 2.0)
                    .copied()
                {
                    merge.focused_region_id = Some(r_hit.region_id);
                    return;
                }
                let layout = merge.layout(lm);
                if y < layout.body_y {
                    return;
                }
                let body_vis_rows = (layout.body_h / lm.line_height).max(1.0) as f64;
                let pane = if x < layout.left_ribbon.x {
                    0
                } else if x < layout.right_ribbon.x {
                    1
                } else {
                    2
                };
                let text_rect = layout.text_rect(pane);
                let pane_scroll = merge.side_scroll_for(pane, body_vis_rows);
                let rel_y = (y - layout.body_y).max(0.0);
                let scroll_x = merge.scroll_x[pane];
                merge.active_pane = pane;

                if pane == 1 {
                    merge.read_selection = None;
                    let line_count = merge.center_doc.text().line_count().max(1);
                    let line = ((pane_scroll + (rel_y / lm.line_height) as f64).floor().max(0.0) as usize)
                        .min(line_count - 1);
                    let chars = doc_line_chars(&merge.center_doc, line);
                    let rel_x = x - (text_rect.x + TEXT_PAD) + scroll_x;
                    let col = x_to_col(&chars, rel_x, tab_width, lm.cell);
                    let pos = merge.center_doc.text().line_col_to_pos(line, col);
                    let anchor = if shift { merge.center_doc.selection.anchor } else { pos };
                    let sel = selection_for_clicks(merge.center_doc.text(), anchor, pos, click_count);
                    merge.center_doc.selection = sel;
                    self.drag = DragState::Text {
                        side: 1,
                        anchor: sel.anchor,
                        click_count,
                    };
                } else {
                    let side_ref = if pane == 0 { &merge.ours } else { &merge.theirs };
                    let line_count = side_ref.text.line_count().max(1);
                    let line = ((pane_scroll + (rel_y / lm.line_height) as f64).floor().max(0.0) as usize)
                        .min(line_count - 1);
                    let chars = diff_side_line_chars(side_ref, line);
                    let rel_x = x - (text_rect.x + TEXT_PAD) + scroll_x;
                    let col = x_to_col(&chars, rel_x, tab_width, lm.cell);
                    let pos = side_ref.text.line_col_to_pos(line, col);
                    let prev_anchor = merge
                        .read_selection
                        .filter(|(p, _)| *p == pane)
                        .map(|(_, s)| s.anchor);
                    let anchor = if shift { prev_anchor.unwrap_or(pos) } else { pos };
                    let sel = selection_for_clicks(&side_ref.text, anchor, pos, click_count);
                    merge.read_selection = Some((pane, sel));
                    self.drag = DragState::Text {
                        side: pane,
                        anchor: sel.anchor,
                        click_count,
                    };
                }
            }
        }
    }

    /// Handles mouse drag in logical coordinates.
    pub fn handle_mouse_drag(&mut self, x: f32, y: f32) {
        let drag = self.drag;
        let lm = self.last_metrics;
        let tab_width = self.tab_width;
        let visible_rows = lm.visible_rows();

        self.mouse_pos = Some((x, y));
        match drag {
            DragState::None => {}
            DragState::SplitDivider => {
                if let ContentMode::File {
                    doc, split_ratio, ..
                } = &mut self.content
                {
                    *split_ratio = (x / self.width.max(1.0)).clamp(0.2, 0.8);
                    let div_x = split_divider_x(self.width, *split_ratio);
                    let pane_lm = LayoutMetrics {
                        width: div_x,
                        ..lm
                    };
                    let max_x = file_max_scroll_x(doc, pane_lm, tab_width);
                    doc.scroll_x = doc.scroll_x.clamp(0.0, max_x);
                }
            }
            DragState::Preview => match &mut self.content {
                ContentMode::PreviewOnly { preview, .. } => preview_mouse_drag(preview, x, y),
                ContentMode::Conversation(conv) => conv.mouse_drag(x, y),
                ContentMode::File {
                    preview: Some(prev),
                    ..
                } => preview_mouse_drag(prev, x, y),
                _ => {}
            },
            DragState::Minimap => {
                if let ContentMode::File { doc, .. } = &mut self.content {
                    let line_count = doc.text().line_count().max(1);
                    let total_rows = doc.folds().row_count(line_count).max(1) as f64;
                    let frac = (y / self.height.max(1.0)).clamp(0.0, 1.0) as f64;
                    let max_y = (total_rows - visible_rows).max(0.0);
                    doc.scroll_line = (frac * max_y).clamp(0.0, max_y);
                }
            }
            DragState::Scrollbar { grab_offset } => {
                let (total_rows, current_scroll) = self.scroll_bounds();
                if let Some((_, thumb_h)) =
                    scrollbar_thumb(self.height, current_scroll, total_rows, visible_rows)
                {
                    self.set_scroll_from_track_y(y - grab_offset, thumb_h);
                }
            }
            DragState::Text {
                side,
                anchor,
                click_count,
            } => {
                let show_blame = self.show_blame_gutter();
                match &mut self.content {
                ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => {}
                ContentMode::File {
                    doc,
                    preview,
                    preview_mode,
                    split_ratio,
                    ..
                } => {
                    let wrap_cols = if self.word_wrap {
                        let pane_w = if *preview_mode == WincPreviewMode::Split
                            && preview.is_some()
                            && lm.width >= 360.0
                        {
                            split_divider_x(lm.width, *split_ratio)
                        } else {
                            lm.width
                        };
                        let pane_lm = LayoutMetrics { width: pane_w, ..lm };
                        let l = file_layout_with_options(
                            pane_lm,
                            doc.text().line_count().max(1),
                            self.minimap,
                            show_blame,
                        );
                        let usable = (l.text.w - TEXT_PAD - SCROLLBAR_HIT_W - 6.0).max(40.0);
                        Some(((usable / lm.cell.max(1.0)).floor() as usize).max(20))
                    } else {
                        None
                    };
                    let pane_lm = if *preview_mode == WincPreviewMode::Split
                        && preview.is_some()
                        && lm.width >= 360.0
                    {
                        LayoutMetrics {
                            width: split_divider_x(lm.width, *split_ratio),
                            ..lm
                        }
                    } else {
                        lm
                    };
                    let layout = file_layout_with_options(
                        pane_lm,
                        doc.text().line_count().max(1),
                        self.minimap,
                        show_blame,
                    );
                    let (_, _, pos) = hit_test_doc_detailed(
                        doc,
                        x,
                        y,
                        layout.text.x,
                        pane_lm,
                        tab_width,
                        wrap_cols,
                    );
                    doc.selection = drag_selection(doc.text(), anchor, pos, click_count);
                }
                ContentMode::Diff {
                    view,
                    right_doc,
                    layout,
                    read_selection,
                    scroll_line,
                    scroll_x,
                    ..
                } => {
                    let (row_idx, text_x) = match *layout {
                        DiffLayout::SideBySide => {
                            let sbs = side_by_side_layout(
                                lm,
                                view.old.text.line_count().max(1),
                                view.new.text.line_count().max(1),
                            );
                            let side_scroll = view.side_scroll(side, *scroll_line, visible_rows).max(0.0);
                            let r = ((side_scroll + (y / lm.line_height) as f64).floor().max(0.0)) as usize;
                            let tx = if side == LEFT {
                                sbs.left_text.x
                            } else {
                                sbs.right_text.x
                            };
                            (r, tx)
                        }
                        DiffLayout::Inline => {
                            let il = inline_diff_layout(
                                lm,
                                view.old.text.line_count().max(1),
                                view.new.text.line_count().max(1),
                            );
                            let disp_row = ((*scroll_line + (y / lm.line_height) as f64).floor().max(0.0)) as usize;
                            let r = view.row_at(side, disp_row as f64).floor().max(0.0) as usize;
                            (r, il.text.x - TEXT_PAD + 4.0)
                        }
                    };
                    if let Some(pos) = hit_test_diff_side(view, side, row_idx, x, text_x, *scroll_x, lm, tab_width) {
                        if side == RIGHT
                            && let Some(doc) = right_doc.as_mut()
                        {
                            doc.selection = drag_selection(doc.text(), anchor, pos, click_count);
                        } else {
                            let sel = drag_selection(&view.side(side).text, anchor, pos, click_count);
                            *read_selection = Some((side, sel));
                        }
                    }
                }
                ContentMode::Merge(merge) => {
                    let layout = merge.layout(lm);
                    let body_vis_rows = (layout.body_h / lm.line_height).max(1.0) as f64;
                    let pane = side.min(2);
                    let text_rect = layout.text_rect(pane);
                    let pane_scroll = merge.side_scroll_for(pane, body_vis_rows);
                    let rel_y = (y - layout.body_y).max(0.0);
                    let scroll_x = merge.scroll_x[pane];
                    if pane == 1 {
                        let line_count = merge.center_doc.text().line_count().max(1);
                        let line = ((pane_scroll + (rel_y / lm.line_height) as f64).floor().max(0.0) as usize)
                            .min(line_count - 1);
                        let chars = doc_line_chars(&merge.center_doc, line);
                        let rel_x = x - (text_rect.x + TEXT_PAD) + scroll_x;
                        let col = x_to_col(&chars, rel_x, tab_width, lm.cell);
                        let pos = merge.center_doc.text().line_col_to_pos(line, col);
                        merge.center_doc.selection =
                            drag_selection(merge.center_doc.text(), anchor, pos, click_count);
                    } else {
                        let side_ref = if pane == 0 { &merge.ours } else { &merge.theirs };
                        let line_count = side_ref.text.line_count().max(1);
                        let line = ((pane_scroll + (rel_y / lm.line_height) as f64).floor().max(0.0) as usize)
                            .min(line_count - 1);
                        let chars = diff_side_line_chars(side_ref, line);
                        let rel_x = x - (text_rect.x + TEXT_PAD) + scroll_x;
                        let col = x_to_col(&chars, rel_x, tab_width, lm.cell);
                        let pos = side_ref.text.line_col_to_pos(line, col);
                        merge.read_selection =
                            Some((pane, drag_selection(&side_ref.text, anchor, pos, click_count)));
                    }
                }
            }
            }
        }
    }

    pub fn handle_mouse_up(&mut self) {
        if matches!(self.drag, DragState::Preview) {
            match &mut self.content {
                ContentMode::PreviewOnly { preview, .. } => preview_mouse_up(preview),
                ContentMode::Conversation(conv) => {
                    if let Some(action) = conv.mouse_up() {
                        self.pending_actions.push(action);
                    }
                }
                ContentMode::File {
                    preview: Some(prev),
                    ..
                } => preview_mouse_up(prev),
                _ => {}
            }
        }
        self.drag = DragState::None;
    }

    /// Handles smooth trackpad / wheel scrolling (`dx`, `dy` in logical pixels; positive `dy` scrolls down).
    pub fn handle_scroll(&mut self, dx: f32, dy: f32) {
        self.handle_scroll_with_mods(dx, dy, false);
    }

    /// Handles trackpad / wheel scrolling with optional zoom modifier (`Cmd`/`Ctrl`).
    pub fn handle_scroll_with_mods(&mut self, dx: f32, dy: f32, zoom_modifier: bool) {
        let lm = self.last_metrics;
        let lh = lm.line_height.max(1.0) as f64;
        let visible_rows = lm.visible_rows();
        let d_lines = dy as f64 / lh;
        let tab_width = self.tab_width;
        let mouse = self.mouse_pos;

        match &mut self.content {
            ContentMode::Empty => {}
            ContentMode::PreviewOnly { preview, .. } => {
                preview_scroll(preview, dx, dy, mouse, zoom_modifier);
            }
            ContentMode::Conversation(conv) => {
                let _ = conv.hscroll_only(dx, mouse);
                let max_y = (conv.total_height() - self.height).max(0.0);
                conv.scroll_y = (conv.scroll_y + dy).clamp(0.0, max_y);
            }
            ContentMode::File {
                doc,
                preview,
                preview_mode,
                split_ratio,
                ..
            } => {
                if *preview_mode == WincPreviewMode::Preview
                    && let Some(prev) = preview.as_mut()
                {
                    preview_scroll(prev, dx, dy, mouse, zoom_modifier);
                    return;
                }
                if *preview_mode == WincPreviewMode::Split
                    && preview.is_some()
                    && self.width >= 360.0
                {
                    let div_x = split_divider_x(self.width, *split_ratio);
                    if mouse.is_some_and(|(mx, _)| mx > div_x) {
                        if let Some(prev) = preview.as_mut() {
                            preview_scroll(prev, dx, dy, mouse, zoom_modifier);
                        }
                        return;
                    }
                    // Scrolling the left source pane also keeps Markdown preview synced.
                    let total_rows = doc.folds().row_count(doc.text().line_count().max(1)) as f64;
                    let max_y = (total_rows - visible_rows * 0.6).max(0.0);
                    doc.scroll_line = (doc.scroll_line + d_lines).clamp(0.0, max_y);
                    let pane_lm = LayoutMetrics {
                        width: div_x,
                        ..lm
                    };
                    let max_x = if self.word_wrap {
                        0.0
                    } else {
                        file_max_scroll_x(doc, pane_lm, tab_width)
                    };
                    doc.scroll_x = (doc.scroll_x + dx).clamp(0.0, max_x);
                    if let Some(PreviewState::Markdown(md)) = preview.as_mut() {
                        md.sync_scroll_to_source_line(doc.scroll_line, doc.text().line_count());
                    }
                    return;
                }
                let total_rows = doc.folds().row_count(doc.text().line_count().max(1)) as f64;
                let max_y = (total_rows - visible_rows * 0.6).max(0.0);
                doc.scroll_line = (doc.scroll_line + d_lines).clamp(0.0, max_y);
                let max_x = if self.word_wrap {
                    0.0
                } else {
                    file_max_scroll_x(doc, lm, tab_width)
                };
                doc.scroll_x = (doc.scroll_x + dx).clamp(0.0, max_x);
            }
            ContentMode::Diff {
                view,
                layout,
                scroll_line,
                scroll_x,
                ..
            } => {
                let total = view.scroll_rows().max(1) as f64;
                let max_y = (total - visible_rows * 0.6).max(0.0);
                *scroll_line = (*scroll_line + d_lines).clamp(0.0, max_y);
                let max_x = diff_max_scroll_x(view, *layout, *scroll_line, lm, tab_width);
                *scroll_x = (*scroll_x + dx).clamp(0.0, max_x);
            }
            ContentMode::Merge(merge) => {
                let layout = merge.layout(lm);
                let body_vis_rows = (layout.body_h / lm.line_height).max(1.0) as f64;
                let total = merge.center_doc.text().line_count().max(1) as f64;
                let max_y = (total - body_vis_rows * 0.6).max(0.0);
                merge.scroll_line = (merge.scroll_line + d_lines).clamp(0.0, max_y);
                let hovered_pane = match mouse {
                    Some((mx, _)) if mx < layout.left_ribbon.x => 0,
                    Some((mx, _)) if mx < layout.right_ribbon.x => 1,
                    Some(_) => 2,
                    None => merge.active_pane.min(2),
                };
                let max_x = merge.max_scroll_x(hovered_pane, layout.text_rect(hovered_pane), lm, tab_width);
                merge.scroll_x[hovered_pane] = (merge.scroll_x[hovered_pane] + dx).clamp(0.0, max_x);
            }
        }
    }

    /// Clamps the current horizontal scroll offset to the visible content bounds.
    pub(crate) fn clamp_horizontal_scroll(&mut self) {
        let lm = self.last_metrics;
        let tab_width = self.tab_width;
        match &mut self.content {
            ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => {}
            ContentMode::File {
                doc,
                preview,
                preview_mode,
                split_ratio,
                ..
            } => {
                let pane_lm = if *preview_mode == WincPreviewMode::Split
                    && preview.is_some()
                    && lm.width >= 360.0
                {
                    LayoutMetrics {
                        width: split_divider_x(lm.width, *split_ratio),
                        ..lm
                    }
                } else {
                    lm
                };
                let max_x = file_max_scroll_x(doc, pane_lm, tab_width);
                doc.scroll_x = doc.scroll_x.clamp(0.0, max_x);
            }
            ContentMode::Diff {
                view,
                layout,
                scroll_line,
                scroll_x,
                ..
            } => {
                let max_x = diff_max_scroll_x(view, *layout, *scroll_line, lm, tab_width);
                *scroll_x = scroll_x.clamp(0.0, max_x);
            }
            ContentMode::Merge(merge) => {
                let layout = merge.layout(lm);
                for pane in 0..3 {
                    let max_x = merge.max_scroll_x(pane, layout.text_rect(pane), lm, tab_width);
                    merge.scroll_x[pane] = merge.scroll_x[pane].clamp(0.0, max_x);
                }
            }
        }
    }

    /// Scrolls the viewport minimally so the active caret is visible.
    pub fn ensure_caret_visible(&mut self) {
        let lm = self.last_metrics;
        let visible = lm.visible_rows();
        let tab_width = self.tab_width;
        let show_blame = self.show_blame_gutter();

        match &mut self.content {
            ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => {}
            ContentMode::File {
                doc,
                preview,
                preview_mode,
                split_ratio,
                ..
            } => {
                let (line, col) = doc.text().pos_to_line_col(doc.selection.head);
                if doc.folds().is_hidden(line) {
                    doc.unfold_at(line);
                }
                let pane_lm = if *preview_mode == WincPreviewMode::Split
                    && preview.is_some()
                    && lm.width >= 360.0
                {
                    LayoutMetrics {
                        width: split_divider_x(lm.width, *split_ratio),
                        ..lm
                    }
                } else {
                    lm
                };
                let layout = file_layout_with_options(
                    pane_lm,
                    doc.text().line_count().max(1),
                    self.minimap,
                    show_blame,
                );
                let mut visual_row = doc.folds().row_of(line);
                if self.word_wrap && doc.folds().rows_of(line) > 1 {
                    let usable = (layout.text.w - TEXT_PAD - SCROLLBAR_HIT_W - 6.0).max(40.0);
                    let wcols = ((usable / pane_lm.cell.max(1.0)).floor() as usize).max(20);
                    let chars = doc_line_chars(doc, line);
                    let breaks = compute_wrap_breaks(&chars, wcols, tab_width);
                    visual_row += breaks.row_of(col.min(chars.len()));
                }
                let row_f = visual_row as f64;
                if row_f < doc.scroll_line {
                    doc.scroll_line = row_f;
                } else if row_f + 1.0 > doc.scroll_line + visible {
                    doc.scroll_line = (row_f + 1.0 - visible).max(0.0);
                }
                if self.word_wrap {
                    doc.scroll_x = 0.0;
                } else {
                    let chars = doc_line_chars(doc, line);
                    let cx = col_x(&chars, col.min(chars.len()), tab_width, pane_lm.cell);
                    let avail = (layout.text.w - TEXT_PAD * 2.0).max(pane_lm.cell * 4.0);
                    if cx < doc.scroll_x {
                        doc.scroll_x = (cx - pane_lm.cell * 4.0).max(0.0);
                    } else if cx > doc.scroll_x + avail {
                        doc.scroll_x = (cx - avail + pane_lm.cell * 4.0).max(0.0);
                    }
                    let max_x = file_max_scroll_x(doc, pane_lm, tab_width);
                    doc.scroll_x = doc.scroll_x.clamp(0.0, max_x);
                }
            }
            ContentMode::Diff {
                view,
                right_doc,
                layout,
                scroll_line,
                scroll_x,
                ..
            } => {
                let Some(doc) = right_doc.as_ref() else {
                    return;
                };
                let (line, col) = doc.text().pos_to_line_col(doc.selection.head);
                view.reveal_line(RIGHT, line);
                let row = view.row_of(RIGHT, line) as f64;
                let pos = view.pos_of(RIGHT, row);
                if pos < *scroll_line {
                    *scroll_line = pos;
                } else if pos + 1.0 > *scroll_line + visible {
                    *scroll_line = (pos + 1.0 - visible).max(0.0);
                }

                let pane_w = match *layout {
                    DiffLayout::SideBySide => side_by_side_layout(
                        lm,
                        view.old.text.line_count().max(1),
                        view.new.text.line_count().max(1),
                    )
                    .right_text
                    .w,
                    DiffLayout::Inline => inline_diff_layout(
                        lm,
                        view.old.text.line_count().max(1),
                        view.new.text.line_count().max(1),
                    )
                    .text
                    .w,
                };
                let chars = diff_side_line_chars(&view.new, line);
                let cx = col_x(&chars, col.min(chars.len()), tab_width, lm.cell);
                let avail = (pane_w - TEXT_PAD * 2.0).max(lm.cell * 4.0);
                if cx < *scroll_x {
                    *scroll_x = (cx - lm.cell * 4.0).max(0.0);
                } else if cx > *scroll_x + avail {
                    *scroll_x = (cx - avail + lm.cell * 4.0).max(0.0);
                }
                let max_x = diff_max_scroll_x(view, *layout, *scroll_line, lm, tab_width);
                *scroll_x = scroll_x.clamp(0.0, max_x);
            }
            ContentMode::Merge(merge) => {
                let layout = merge.layout(lm);
                let body_vis_rows = (layout.body_h / lm.line_height).max(1.0) as f64;
                let (line, col) = merge
                    .center_doc
                    .text()
                    .pos_to_line_col(merge.center_doc.selection.head);
                let line_f = line as f64;
                if line_f < merge.scroll_line {
                    merge.scroll_line = line_f;
                } else if line_f + 1.0 > merge.scroll_line + body_vis_rows {
                    merge.scroll_line = (line_f + 1.0 - body_vis_rows).max(0.0);
                }
                let chars = doc_line_chars(&merge.center_doc, line);
                let cx = col_x(&chars, col.min(chars.len()), tab_width, lm.cell);
                let avail = (layout.center_text.w - TEXT_PAD * 2.0).max(lm.cell * 4.0);
                if cx < merge.scroll_x[1] {
                    merge.scroll_x[1] = (cx - lm.cell * 4.0).max(0.0);
                } else if cx > merge.scroll_x[1] + avail {
                    merge.scroll_x[1] = (cx - avail + lm.cell * 4.0).max(0.0);
                }
                let max_x = merge.max_scroll_x(1, layout.center_text, lm, tab_width);
                merge.scroll_x[1] = merge.scroll_x[1].clamp(0.0, max_x);
            }
        }
    }

    fn scroll_bounds(&self) -> (f64, f64) {
        match &self.content {
            ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => (1.0, 0.0),
            ContentMode::File { doc, .. } => (
                doc.folds().row_count(doc.text().line_count().max(1)).max(1) as f64,
                doc.scroll_line,
            ),
            ContentMode::Diff {
                view, scroll_line, ..
            } => (view.scroll_rows().max(1) as f64, *scroll_line),
            ContentMode::Merge(merge) => (
                merge.center_doc.text().line_count().max(1) as f64,
                merge.scroll_line,
            ),
        }
    }

    fn set_scroll_from_track_y(&mut self, thumb_top: f32, thumb_h: f32) {
        let track_h = (self.height - 8.0 - thumb_h).max(1.0);
        let frac = ((thumb_top - 4.0) / track_h).clamp(0.0, 1.0) as f64;
        let visible_rows = self.last_metrics.visible_rows();
        match &mut self.content {
            ContentMode::Empty | ContentMode::PreviewOnly { .. } | ContentMode::Conversation(_) => {}
            ContentMode::File { doc, .. } => {
                let total = doc.folds().row_count(doc.text().line_count().max(1)) as f64;
                let max_y = (total - visible_rows).max(0.0);
                doc.scroll_line = frac * max_y;
            }
            ContentMode::Diff {
                view, scroll_line, ..
            } => {
                let max_y = (view.scroll_rows() as f64 - visible_rows).max(0.0);
                *scroll_line = frac * max_y;
            }
            ContentMode::Merge(merge) => {
                let max_y = (merge.center_doc.text().line_count() as f64 - visible_rows).max(0.0);
                merge.scroll_line = frac * max_y;
            }
        }
    }
}

fn run_doc_special_command(
    doc: &mut winc_editor::Document,
    cmd: WincCommand,
    tab_width: usize,
) -> bool {
    match cmd {
        WincCommand::AddNextOccurrence => doc.add_next_occurrence().unwrap_or(false),
        WincCommand::SelectAllOccurrences => doc.select_all_occurrences().unwrap_or(0) > 0,
        WincCommand::AddCursorAbove => doc.add_cursor_vertically(false, tab_width),
        WincCommand::AddCursorBelow => doc.add_cursor_vertically(true, tab_width),
        WincCommand::CollapseCursors => doc.collapse_selections(),
        WincCommand::Fold => doc.run_fold(FoldCommand::Fold, tab_width),
        WincCommand::Unfold => doc.run_fold(FoldCommand::Unfold, tab_width),
        WincCommand::ToggleFold => doc.run_fold(FoldCommand::Toggle, tab_width),
        WincCommand::FoldAll => doc.run_fold(FoldCommand::FoldAll, tab_width),
        WincCommand::UnfoldAll => doc.run_fold(FoldCommand::UnfoldAll, tab_width),
        _ => false,
    }
}

#[allow(clippy::too_many_arguments)]
fn file_hover_cursor(
    doc: &mut winc_editor::Document,
    x: f32,
    y: f32,
    lm: LayoutMetrics,
    tab_width: usize,
    wrap_cols: Option<usize>,
    minimap: bool,
    sticky_scroll: bool,
    show_blame: bool,
    blame: Option<&winc_editor::git::Blame>,
    cmd: bool,
) -> (
    WincCursorKind,
    Option<(usize, std::ops::Range<usize>, String)>,
    Option<u32>,
) {
    let line_count = doc.text().line_count().max(1);
    let layout = file_layout_with_options(lm, line_count, minimap, show_blame);
    if let Some(bg) = layout.blame_gutter
        && bg.contains(x, y)
    {
        if let Some(bl) = blame {
            let total_rows = doc.folds().row_count(line_count).max(1);
            let row = ((doc.scroll_line + (y / lm.line_height) as f64)
                .floor()
                .max(0.0) as usize)
                .min(total_rows - 1);
            let (line_idx, _) = doc.folds().line_and_part(row);
            if let Some(&cidx) = bl.lines.get(line_idx)
                && let Some(commit) = bl.commits.get(cidx as usize)
            {
                let cursor = if commit.uncommitted {
                    WincCursorKind::Arrow
                } else {
                    WincCursorKind::PointingHand
                };
                return (cursor, None, Some(cidx));
            }
        }
        return (WincCursorKind::Arrow, None, None);
    }
    if let Some(mm) = layout.minimap
        && mm.contains(x, y)
    {
        return (WincCursorKind::Arrow, None, None);
    }
    if sticky_scroll && doc.scroll_line >= 1.0 && !doc.is_large() {
        let first_row = doc.scroll_line.floor().max(0.0) as usize;
        let first_line = doc.folds().line_of_row(first_row);
        let sticky = compute_sticky_lines(doc, first_line, first_row, tab_width);
        let sticky_h = sticky.len() as f32 * lm.line_height;
        if !sticky.is_empty() && y >= 0.0 && y < sticky_h && x <= layout.text.right() {
            return (WincCursorKind::PointingHand, None, None);
        }
    }
    if layout.fold_gutter.contains(x, y) {
        return (WincCursorKind::PointingHand, None, None);
    }
    if layout.gutter.contains(x, y) {
        return (WincCursorKind::Arrow, None, None);
    }
    if cmd && layout.text.contains(x, y) {
        let (line_idx, col, _) =
            hit_test_doc_detailed(doc, x, y, layout.text.x, lm, tab_width, wrap_cols);
        if let Some((cols, target)) = detect_source_link(doc, line_idx, col) {
            return (WincCursorKind::PointingHand, Some((line_idx, cols, target)), None);
        }
    }
    (WincCursorKind::IBeam, None, None)
}

fn detect_source_link(
    doc: &winc_editor::Document,
    line_idx: usize,
    col: usize,
) -> Option<(std::ops::Range<usize>, String)> {
    let line_obj = doc.text().line_prefix(line_idx, 16 * 1024);
    let slice = line_obj.slice();
    let line_str: std::borrow::Cow<'_, str> = match slice.as_str() {
        Some(s) => std::borrow::Cow::Borrowed(s),
        None => std::borrow::Cow::Owned(slice.to_string()),
    };
    let is_md = doc.highlighter.language().id == "markdown";
    let link = links::link_at(&line_str, col, is_md)?;
    let target = match link.target {
        links::Target::Address(a) | links::Target::Wiki(a) => a,
    };
    if target.is_empty() || target.starts_with('#') {
        return None;
    }
    Some((link.cols, target))
}

fn resolve_source_link_action(
    doc: &winc_editor::Document,
    line_idx: usize,
    col: usize,
) -> Option<PendingAction> {
    let (_, target) = detect_source_link(doc, line_idx, col)?;
    if target.starts_with("http://")
        || target.starts_with("https://")
        || target.starts_with("mailto:")
    {
        return Some(PendingAction {
            kind: WincActionKind::OpenUrl,
            payload: target,
        });
    }
    let resolved = if let Some(stripped) = target.strip_prefix("file://") {
        stripped.to_owned()
    } else if target.starts_with('/') {
        target
    } else if let Some(parent) = doc.path.as_deref().and_then(|p| p.parent()) {
        parent.join(&target).to_string_lossy().into_owned()
    } else {
        target
    };
    Some(PendingAction {
        kind: WincActionKind::OpenFile,
        payload: resolved,
    })
}

fn hit_test_doc_detailed(
    doc: &winc_editor::Document,
    x: f32,
    y: f32,
    text_x: f32,
    lm: crate::render::LayoutMetrics,
    tab_width: usize,
    wrap_cols: Option<usize>,
) -> (usize, usize, usize) {
    let line_count = doc.text().line_count().max(1);
    let total_rows = doc.folds().row_count(line_count).max(1);
    let visual_row = ((doc.scroll_line + (y / lm.line_height) as f64)
        .floor()
        .max(0.0) as usize)
        .min(total_rows - 1);
    let (line, part) = doc.folds().line_and_part(visual_row);
    let line = line.min(line_count - 1);
    let chars = doc_line_chars(doc, line);
    let scroll_x = if wrap_cols.is_some() { 0.0 } else { doc.scroll_x };
    let col = if let Some(wcols) = wrap_cols
        && doc.folds().rows_of(line) > 1
    {
        let breaks = compute_wrap_breaks(&chars, wcols, tab_width);
        let safe_part = part.min(breaks.rows().saturating_sub(1));
        let range = breaks.range(safe_part, chars.len());
        let indent_px = breaks.indent_of(safe_part) as f32 * lm.cell;
        let rel_x = x - (text_x + TEXT_PAD + indent_px);
        let local_col = x_to_col(&chars[range.clone()], rel_x, tab_width, lm.cell);
        (range.start + local_col).min(chars.len())
    } else {
        let rel_x = x - (text_x + TEXT_PAD) + scroll_x;
        x_to_col(&chars, rel_x, tab_width, lm.cell)
    };
    let pos = doc.text().line_col_to_pos(line, col);
    (line, col, pos)
}

#[allow(clippy::too_many_arguments)]
fn hit_test_diff_side(
    view: &DiffView,
    side: usize,
    row_idx: usize,
    x: f32,
    text_x: f32,
    scroll_x: f32,
    lm: crate::render::LayoutMetrics,
    tab_width: usize,
) -> Option<usize> {
    let rows = &view.rows[side];
    if rows.is_empty() {
        return None;
    }
    let clamped = row_idx.min(rows.len() - 1);
    let line = match rows[clamped] {
        SideRow::Line { line, .. } => line,
        SideRow::Fold { ref lines, .. } => lines.start,
    };
    let side_ref = view.side(side);
    if line >= side_ref.text.line_count() {
        return Some(side_ref.text.end_pos());
    }
    let chars = diff_side_line_chars(side_ref, line);
    let rel_x = x - (text_x + TEXT_PAD) + scroll_x;
    let col = x_to_col(&chars, rel_x, tab_width, lm.cell);
    Some(side_ref.text.line_col_to_pos(line, col))
}

fn selection_for_clicks(text: &impl Lines, anchor: usize, pos: usize, click_count: u32) -> Selection {
    match click_count {
        2 => {
            let (a, b) = movement::word_at(text, pos);
            Selection::new(a, b)
        }
        3 => {
            let line = text.line_of(pos);
            let start = text.line_start(line);
            let end = if line + 1 < text.line_count() {
                text.line_start(line + 1)
            } else {
                text.end_pos()
            };
            Selection::new(start, end)
        }
        _ => Selection::new(anchor, pos),
    }
}

fn drag_selection(text: &impl Lines, anchor: usize, pos: usize, click_count: u32) -> Selection {
    match click_count {
        2 => {
            let (a0, a1) = movement::word_at(text, anchor);
            let (p0, p1) = movement::word_at(text, pos);
            if pos >= anchor {
                Selection::new(a0, p1)
            } else {
                Selection::new(a1, p0)
            }
        }
        3 => {
            let a_line = text.line_of(anchor);
            let p_line = text.line_of(pos);
            let first = a_line.min(p_line);
            let last = a_line.max(p_line);
            let start = text.line_start(first);
            let end = if last + 1 < text.line_count() {
                text.line_start(last + 1)
            } else {
                text.end_pos()
            };
            if pos >= anchor {
                Selection::new(start, end)
            } else {
                Selection::new(end, start)
            }
        }
        _ => Selection::new(anchor, pos),
    }
}

fn preview_cursor(preview: &PreviewState, x: f32, y: f32) -> WincCursorKind {
    match preview {
        PreviewState::Markdown(md) => md.cursor_at(x, y),
        PreviewState::Picture(_) | PreviewState::Table(_) | PreviewState::Pdf(_) => {
            WincCursorKind::Arrow
        }
    }
}

fn preview_mouse_down(
    preview: &mut PreviewState,
    x: f32,
    y: f32,
    shift: bool,
    click_count: u32,
) -> (Option<usize>, Option<PendingAction>) {
    match preview {
        PreviewState::Markdown(md) => md.mouse_down(x, y, shift, click_count),
        PreviewState::Picture(pic) => {
            pic.mouse_down(x, y, click_count);
            (None, None)
        }
        PreviewState::Table(_) | PreviewState::Pdf(_) => (None, None),
    }
}

fn preview_mouse_drag(preview: &mut PreviewState, x: f32, y: f32) {
    match preview {
        PreviewState::Markdown(md) => md.mouse_drag(x, y),
        PreviewState::Picture(pic) => pic.mouse_drag(x, y),
        PreviewState::Table(_) | PreviewState::Pdf(_) => {}
    }
}

fn preview_mouse_up(preview: &mut PreviewState) {
    match preview {
        PreviewState::Markdown(md) => md.mouse_up(),
        PreviewState::Picture(pic) => pic.mouse_up(),
        PreviewState::Table(_) | PreviewState::Pdf(_) => {}
    }
}

fn preview_scroll(
    preview: &mut PreviewState,
    dx: f32,
    dy: f32,
    mouse: Option<(f32, f32)>,
    zoom_modifier: bool,
) {
    match preview {
        PreviewState::Markdown(md) => md.scroll(dx, dy, mouse),
        PreviewState::Picture(pic) => pic.scroll(dx, dy, zoom_modifier),
        PreviewState::Table(tbl) => tbl.scroll(dx, dy),
        PreviewState::Pdf(pdf_prev) => pdf_prev.scroll(dx, dy, zoom_modifier),
    }
}

/// Toggles `[ ]` <-> `[x]` at `byte_offset` in a Markdown `Document` as one undoable edit.
fn toggle_markdown_checkbox(doc: &mut winc_editor::Document, byte_offset: usize) {
    if doc.readonly {
        return;
    }
    let Some(rope) = doc.text().rope() else {
        return;
    };
    if byte_offset + 3 > rope.len_bytes() {
        return;
    }
    let char_idx = rope.byte_to_char(byte_offset);
    let end_char = rope.byte_to_char(byte_offset + 3);
    let slice = rope.slice(char_idx..end_char).to_string();
    let replacement = match slice.as_str() {
        "[ ]" => "[x]",
        "[x]" | "[X]" => "[ ]",
        _ => return,
    };
    let prev_sel = doc.selection;
    doc.selection = Selection::new(char_idx, end_char);
    doc.execute(Command::Insert(replacement.to_owned()), 24, 4);
    doc.selection = prev_sel;
}

/// Expands a collapsed diff fold while preserving the user's current viewport anchor.
///
/// - Top-of-file folds (`gap == 0`) have no hunk above them, so anchor to the bottom of the
///   expanded range to keep the code below the fold stationary on screen.
/// - Bottom-of-file folds (`gap == view.hunks.len()`) have no hunk below them, so anchor to the
///   top of the expanded range to keep the code above the fold stationary on screen.
/// - Middle folds anchor to whichever side currently occupies the majority of the viewport:
///   upper-half clicks keep the code below fixed (revealing lines upward above it), while
///   lower-half clicks keep the code above fixed (revealing lines downward below it).
#[allow(clippy::too_many_arguments)]
fn expand_diff_fold_preserving_scroll(
    view: &mut DiffView,
    layout: DiffLayout,
    side: usize,
    gap: usize,
    hidden_lines: std::ops::Range<usize>,
    fold_screen_row: f64,
    visible_rows: f64,
    scroll_line: &mut f64,
) {
    if hidden_lines.is_empty() {
        view.expand(gap);
        view.focus = None;
        return;
    }

    let hunk_count = view.hunks.len();
    let anchor_below = if gap == 0 {
        true
    } else if gap >= hunk_count {
        false
    } else {
        fold_screen_row < visible_rows * 0.5
    };

    // Place the last expanded line (when anchoring below) or the first expanded line (when
    // anchoring above) at the clicked fold's screen row so the adjacent content stays fixed.
    let anchor_line = if anchor_below {
        hidden_lines.end - 1
    } else {
        hidden_lines.start
    };

    view.expand(gap);
    view.focus = None;

    let new_anchor_row = view.row_of(side, anchor_line) as f64;
    let new_scroll = match layout {
        DiffLayout::SideBySide => {
            let target_side_scroll = (new_anchor_row - fold_screen_row).max(0.0);
            view.pos_of_top(side, target_side_scroll, visible_rows)
        }
        DiffLayout::Inline => {
            let new_disp_row = view.pos_of(side, new_anchor_row);
            (new_disp_row - fold_screen_row).max(0.0)
        }
    };

    let max_y = (view.scroll_rows().max(1) as f64 - visible_rows * 0.6).max(0.0);
    *scroll_line = new_scroll.clamp(0.0, max_y);
}
