#ifndef WINC_EMBED_H
#define WINC_EMBED_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Opaque handle to an embedded Winc editor/diff/preview viewport instance.
typedef struct WincEmbed WincEmbed;

// Active view mode of a WincEmbed instance.
typedef enum WincViewMode {
    WINC_MODE_EMPTY = 0,
    WINC_MODE_FILE = 1,
    WINC_MODE_DIFF_SIDE_BY_SIDE = 2,
    WINC_MODE_DIFF_INLINE = 3,
    WINC_MODE_MERGE_THREE_WAY = 4,
    WINC_MODE_CONVERSATION = 5,
} WincViewMode;

// Three-way merge actions routed into Winc's native 3-pane merge viewport.
typedef enum WincMergeAction {
    WINC_MERGE_PREV_CONFLICT = 1,
    WINC_MERGE_NEXT_CONFLICT = 2,
    WINC_MERGE_ACCEPT_LEFT_FOCUSED = 3,
    WINC_MERGE_ACCEPT_RIGHT_FOCUSED = 4,
    WINC_MERGE_ACCEPT_BOTH_FOCUSED = 5,
    WINC_MERGE_APPLY_NON_CONFLICTING = 6,
    WINC_MERGE_RESOLVE_ALL_LEFT = 7,
    WINC_MERGE_RESOLVE_ALL_RIGHT = 8,
    WINC_MERGE_RESET_AUTO_APPLY = 9,
    WINC_MERGE_RESET_TO_BASE = 10,
    WINC_MERGE_UNDO = 11,
    WINC_MERGE_REDO = 12,
} WincMergeAction;

// Status snapshot for an active 3-way merge viewport.
typedef struct WincMergeStatus {
    bool is_active;
    uint64_t total_conflicts;
    uint64_t unresolved_conflicts;
    uint64_t unapplied_non_conflicting;
    bool focused_conflict_unresolved;
    bool can_undo;
    bool can_redo;
    bool has_unsaved_changes;
} WincMergeStatus;

// Built-in Winc preview kind for the currently opened file.
typedef enum WincPreviewKind {
    WINC_PREVIEW_NONE = 0,
    WINC_PREVIEW_MARKDOWN = 1,
    WINC_PREVIEW_SVG = 2,
    WINC_PREVIEW_IMAGE = 3,
    WINC_PREVIEW_TABLE = 4,
    WINC_PREVIEW_DOCUMENT = 5,
    WINC_PREVIEW_PDF = 6,
} WincPreviewKind;

// Active display mode for files that support Winc preview rendering.
typedef enum WincPreviewMode {
    WINC_PREVIEW_MODE_SOURCE = 0,
    WINC_PREVIEW_MODE_SPLIT = 1,
    WINC_PREVIEW_MODE_PREVIEW = 2,
} WincPreviewMode;

// Cursor shape requested under the current pointer position.
typedef enum WincCursorKind {
    WINC_CURSOR_ARROW = 0,
    WINC_CURSOR_IBEAM = 1,
    WINC_CURSOR_POINTING_HAND = 2,
    WINC_CURSOR_RESIZE_LEFT_RIGHT = 3,
} WincCursorKind;

// Host action emitted by user interaction inside a Winc preview.
typedef enum WincActionKind {
    WINC_ACTION_NONE = 0,
    WINC_ACTION_OPEN_URL = 1,
    WINC_ACTION_OPEN_FILE = 2,
    WINC_ACTION_COPIED_TEXT = 3,
    WINC_ACTION_CONV_ACTION = 4,
    WINC_ACTION_BLAME_CLICK = 5,
} WincActionKind;

// Keyboard command codes forwarded from the native host view.
typedef enum WincCommand {
    WINC_CMD_MOVE_LEFT = 1,
    WINC_CMD_MOVE_RIGHT = 2,
    WINC_CMD_MOVE_UP = 3,
    WINC_CMD_MOVE_DOWN = 4,
    WINC_CMD_LINE_START = 5,
    WINC_CMD_LINE_END = 6,
    WINC_CMD_DOC_START = 7,
    WINC_CMD_DOC_END = 8,
    WINC_CMD_PAGE_UP = 9,
    WINC_CMD_PAGE_DOWN = 10,
    WINC_CMD_SELECT_ALL = 11,
    WINC_CMD_NEWLINE = 12,
    WINC_CMD_BACKSPACE = 13,
    WINC_CMD_DELETE = 14,
    WINC_CMD_DELETE_TO_LINE_START = 15,
    WINC_CMD_DELETE_TO_LINE_END = 16,
    WINC_CMD_INDENT = 17,
    WINC_CMD_OUTDENT = 18,
    WINC_CMD_UNDO = 19,
    WINC_CMD_REDO = 20,
    WINC_CMD_TOGGLE_COMMENT = 21,
    WINC_CMD_DELETE_LINE = 22,
    WINC_CMD_MOVE_LINE_UP = 23,
    WINC_CMD_MOVE_LINE_DOWN = 24,
    WINC_CMD_COPY_LINE_UP = 25,
    WINC_CMD_COPY_LINE_DOWN = 26,
    WINC_CMD_JOIN_LINES = 27,
    WINC_CMD_TRIM_TRAILING_WHITESPACE = 28,
    WINC_CMD_CASE_UPPER = 29,
    WINC_CMD_CASE_LOWER = 30,
    WINC_CMD_JUMP_TO_BRACKET = 31,
    WINC_CMD_EXPAND_SELECTION = 32,
    WINC_CMD_SHRINK_SELECTION = 33,
    WINC_CMD_ADD_NEXT_OCCURRENCE = 34,
    WINC_CMD_SELECT_ALL_OCCURRENCES = 35,
    WINC_CMD_ADD_CURSOR_ABOVE = 36,
    WINC_CMD_ADD_CURSOR_BELOW = 37,
    WINC_CMD_COLLAPSE_CURSORS = 38,
    WINC_CMD_FOLD = 39,
    WINC_CMD_UNFOLD = 40,
    WINC_CMD_TOGGLE_FOLD = 41,
    WINC_CMD_FOLD_ALL = 42,
    WINC_CMD_UNFOLD_ALL = 43,
    WINC_CMD_FORMAT_JSON_PRETTY = 44,
    WINC_CMD_FORMAT_JSON_COMPACT = 45,
} WincCommand;

// Diff layout options.
typedef enum WincDiffLayout {
    WINC_DIFF_LAYOUT_SIDE_BY_SIDE = 0,
    WINC_DIFF_LAYOUT_INLINE = 1,
} WincDiffLayout;

// Result of checking/reloading the backing file on disk.
typedef enum WincDiskSyncResult {
    WINC_DISK_SYNC_UNCHANGED = 0,
    WINC_DISK_SYNC_RELOADED = 1,
    WINC_DISK_SYNC_CONFLICT = 2,
    WINC_DISK_SYNC_DELETED = 3,
    WINC_DISK_SYNC_ERROR = 4,
} WincDiskSyncResult;

// Status snapshot returned to the host UI.
typedef struct WincStatus {
    WincViewMode mode;
    bool is_large_file;
    bool is_dirty;
    bool is_read_only;
    bool can_save;
    bool in_conflict;
    bool deleted_on_disk;
    bool has_selection;
    bool has_preedit;
    bool diff_is_identical;
    bool fell_back_from_diff_too_large;
    uint64_t line_count;
    uint64_t cursor_line;       // 1-based
    uint64_t cursor_col;        // 1-based
    uint64_t additions;
    uint64_t deletions;
    uint64_t hunk_count;
    int64_t current_hunk_index; // 0-based, or -1 if none
    uint64_t search_matches;
    int64_t search_current;     // 0-based, or -1 if none
    bool search_truncated;
    bool search_has_error;
    WincPreviewKind preview_kind;
    WincPreviewMode preview_mode;
    bool can_preview;
    bool can_edit_source;
    WincCursorKind cursor_kind;
    float preview_zoom;
    uint32_t media_width;
    uint32_t media_height;
    uint32_t page_count;
    uint32_t current_page;
    uint32_t sheet_count;
    uint32_t active_sheet;
    uint32_t cursor_count;
    bool word_wrap;
    bool sticky_scroll;
    bool minimap;
    bool has_folds;
    bool blame_gutter_visible;
    bool inline_blame_visible;
    bool has_blame_data;
} WincStatus;

// Caret rectangle in logical viewport coordinates (top-left origin, Y down).
typedef struct WincRect {
    float x;
    float y;
    float w;
    float h;
} WincRect;

// Lifecycle
WincEmbed *winc_embed_new(float width, float height, float scale, bool dark, float font_size);
void winc_embed_free(WincEmbed *handle);

// Viewport & appearance
void winc_embed_resize(WincEmbed *handle, float width, float height, float scale);
void winc_embed_set_theme(WincEmbed *handle, bool dark);
void winc_embed_set_theme_background(WincEmbed *handle, bool use_custom_bg, uint32_t bg_rgb);
void winc_embed_set_focused(WincEmbed *handle, bool focused);
void winc_embed_set_caret_visible(WincEmbed *handle, bool visible);

// Opening documents & diffs
// Opens a file from disk (automatically detects Winc native preview formats and
// Rope <= 16 MiB vs LargeText > 16 MiB). Returns true on success.
bool winc_embed_open_file(WincEmbed *handle, const char *path_utf8);
bool winc_embed_open_file_with_mode(
    WincEmbed *handle,
    const char *path_utf8,
    WincPreviewMode initial_mode
);

// Opens an in-memory Markdown string directly in Winc's native Markdown previewer.
// When `inline_mode` is true, layout uses full available width, compact vertical padding,
// and omits standalone document chrome (TOC bars and vertical overlay scrollbar).
bool winc_embed_open_markdown_text(
    WincEmbed *handle,
    const char *markdown_utf8,
    const char *base_dir_utf8,
    bool inline_mode,
    bool use_custom_bg,
    uint32_t bg_rgb
);

// Updates the optional custom background color for inline Markdown preview.
void winc_embed_set_markdown_background(
    WincEmbed *handle,
    bool use_custom_bg,
    uint32_t bg_rgb
);

// Lays out the active Markdown preview for `width` (logical points) and returns its
// total content height in logical points (0 if not in Markdown preview mode).
float winc_embed_markdown_content_height(WincEmbed *handle, float width);

// Sets the vertical scroll offset (logical points) for virtualized inline Markdown rendering.
void winc_embed_set_markdown_scroll_y(WincEmbed *handle, float scroll_y);

// Horizontally scrolls a wide table under `(x, y)` in logical viewport coordinates.
// Returns true if a scrollable table consumed the delta.
bool winc_embed_markdown_hscroll(WincEmbed *handle, float dx, float x, float y);

// Opens an in-memory encoded image (PNG/JPEG/GIF/WebP/BMP/ICO/SVG) in Winc's native previewer.
bool winc_embed_open_image_bytes(
    WincEmbed *handle,
    const uint8_t *bytes,
    size_t len,
    const char *display_name_utf8
);

// Opens pre-decoded straight RGBA8 pixels in Winc's native image previewer
// (used for macOS-only formats like HEIC/TIFF/ICNS decoded via ImageIO).
bool winc_embed_open_image_rgba(
    WincEmbed *handle,
    const uint8_t *rgba,
    size_t rgba_len,
    uint32_t width,
    uint32_t height,
    bool transparent,
    uint32_t density,
    uint64_t file_size,
    const char *display_name_utf8
);

// Preview controls (Markdown / SVG / Image / Table / Document / PDF)
void winc_embed_set_preview_mode(WincEmbed *handle, WincPreviewMode mode);
void winc_embed_set_split_ratio(WincEmbed *handle, float ratio);
void winc_embed_set_zoom(WincEmbed *handle, float zoom);
void winc_embed_zoom_by(WincEmbed *handle, float factor);
void winc_embed_set_active_sheet(WincEmbed *handle, uint32_t index);
char *winc_embed_copy_sheet_name(const WincEmbed *handle, uint32_t index);
char *winc_embed_take_action(WincEmbed *handle, WincActionKind *out_kind);

// Opens an editable diff between `old_bytes` (e.g. HEAD/base content; may be NULL if
// file is newly added) and a working-tree file at `new_path_utf8` (or `new_bytes` if
// `new_path_utf8` is NULL / deleted).
bool winc_embed_open_diff(
    WincEmbed *handle,
    const uint8_t *old_bytes,
    size_t old_len,
    bool old_missing,
    const char *new_path_utf8,
    const uint8_t *new_bytes,
    size_t new_len,
    bool new_missing,
    const char *display_name_utf8,
    WincDiffLayout layout
);

// Opens a read-only in-memory diff between two UTF-8 buffers (e.g., synthetic patches).
bool winc_embed_open_memory_diff(
    WincEmbed *handle,
    const uint8_t *old_bytes,
    size_t old_len,
    const uint8_t *new_bytes,
    size_t new_len,
    const char *display_name_utf8,
    WincDiffLayout layout
);

// Opens an interactive 3-way merge viewport (Left: Ours | Center: Editable Result | Right: Theirs).
bool winc_embed_open_merge(
    WincEmbed *handle,
    const uint8_t *base_bytes,
    size_t base_len,
    const uint8_t *ours_bytes,
    size_t ours_len,
    const uint8_t *theirs_bytes,
    size_t theirs_len,
    const char *display_name_utf8,
    const char *left_title_utf8,
    const char *center_title_utf8,
    const char *right_title_utf8,
    bool auto_apply_non_conflicting
);
WincMergeStatus winc_embed_merge_status(const WincEmbed *handle);
bool winc_embed_merge_action(WincEmbed *handle, WincMergeAction action);

void winc_embed_set_diff_layout(WincEmbed *handle, WincDiffLayout layout);
bool winc_embed_move_hunk(WincEmbed *handle, int32_t delta);
void winc_embed_jump_to_hunk(WincEmbed *handle, uint64_t index);

// Jumps to 1-based inclusive line range [start_line, end_line] in file mode,
// scrolls `start_line` near the top of the viewport, and highlights the range.
// Passing `start_line == 0` clears the highlight.
void winc_embed_highlight_lines(WincEmbed *handle, uint64_t start_line, uint64_t end_line);

// Jumps the caret to a 1-based line (and optional 1-based column) in file mode.
void winc_embed_goto_line(WincEmbed *handle, uint64_t line_1based, uint64_t col_1based);

// Editor view options (word wrap, sticky scope headers, code minimap, git blame).
void winc_embed_set_word_wrap(WincEmbed *handle, bool enabled);
void winc_embed_set_sticky_scroll(WincEmbed *handle, bool enabled);
void winc_embed_set_minimap(WincEmbed *handle, bool enabled);
void winc_embed_set_blame_gutter_visible(WincEmbed *handle, bool visible);
void winc_embed_set_inline_blame_visible(WincEmbed *handle, bool visible);
void winc_embed_set_blame_wire(WincEmbed *handle, const char *wire_utf8);

// Stateless, thread-safe Git Blame runner powered by upstream `winc_editor::git::Git::blame`.
// Caller must release non-NULL out strings via `winc_embed_string_free`.
bool winc_run_git_blame_wire(
    const char *root_utf8,
    const char *path_utf8,
    const char *contents_utf8,
    char **out_wire,
    char **out_error
);

// Encoding & line-ending conversion.
bool winc_embed_set_line_ending(WincEmbed *handle, bool crlf);
bool winc_embed_reopen_with_encoding(WincEmbed *handle, const char *encoding_label_utf8);
bool winc_embed_set_save_encoding(WincEmbed *handle, const char *encoding_label_utf8);

// Document outline / symbols as a newly allocated JSON array string.
char *winc_embed_copy_symbols_json(const WincEmbed *handle);

// Stateless, thread-safe external formatter powered by upstream `winc_editor::format`.
// Caller must release non-NULL out strings via `winc_embed_string_free`.
bool winc_format_text_external(
    const char *path_utf8,
    const char *root_utf8,
    const char *text_utf8,
    bool crlf,
    char **out_formatted,
    char **out_tool_name,
    char **out_error
);

// Rendering
bool winc_embed_render(WincEmbed *handle);

bool winc_embed_pixels(
    const WincEmbed *handle,
    const uint32_t **out_ptr,
    uint32_t *out_width,
    uint32_t *out_height
);

// Input: keyboard, IME, clipboard, editing, saving
void winc_embed_command(WincEmbed *handle, WincCommand cmd, bool extend, bool word);
void winc_embed_insert_text(WincEmbed *handle, const char *text_utf8);
void winc_embed_paste(WincEmbed *handle, const char *text_utf8);
void winc_embed_set_preedit(WincEmbed *handle, const char *text_utf8);
void winc_embed_clear_selection(WincEmbed *handle);
bool winc_embed_save(WincEmbed *handle);

// Disk synchronization & external-modification conflict resolution (ported from Winc).
WincDiskSyncResult winc_embed_sync_with_disk(WincEmbed *handle);
bool winc_embed_check_overwrite(WincEmbed *handle);
bool winc_embed_take_disk_version(WincEmbed *handle);
void winc_embed_keep_mine(WincEmbed *handle);
char *winc_embed_copy_disk_text(const WincEmbed *handle);

char *winc_embed_copy_selection(const WincEmbed *handle);
char *winc_embed_cut_selection(WincEmbed *handle);
char *winc_embed_copy_all_text(const WincEmbed *handle, size_t max_bytes);
bool winc_embed_replace_all_text(WincEmbed *handle, const char *text_utf8);

// Input: mouse & scroll (coordinates in logical points, top-left origin, Y down)
void winc_embed_mouse_down(
    WincEmbed *handle,
    float x,
    float y,
    uint32_t click_count,
    bool shift
);
void winc_embed_mouse_down_with_mods(
    WincEmbed *handle,
    float x,
    float y,
    uint32_t click_count,
    bool shift,
    bool alt,
    bool cmd
);
void winc_embed_mouse_drag(WincEmbed *handle, float x, float y);
void winc_embed_mouse_up(WincEmbed *handle);
void winc_embed_mouse_move(WincEmbed *handle, float x, float y);
void winc_embed_mouse_move_with_mods(WincEmbed *handle, float x, float y, bool cmd);
void winc_embed_scroll(WincEmbed *handle, float dx, float dy);
void winc_embed_scroll_with_mods(WincEmbed *handle, float dx, float dy, bool zoom_modifier);

// In-document search & replace
void winc_embed_set_search(
    WincEmbed *handle,
    const char *query_utf8,
    bool match_case,
    bool whole_word,
    bool regex
);
void winc_embed_search_next(WincEmbed *handle, bool backwards);
bool winc_embed_replace_current(WincEmbed *handle, const char *replacement_utf8);
uint64_t winc_embed_replace_all(WincEmbed *handle, const char *replacement_utf8);
void winc_embed_set_markdown_active_match(WincEmbed *handle, int64_t match_index);
uint64_t winc_embed_markdown_match_count(WincEmbed *handle);
WincRect winc_embed_markdown_match_rect(WincEmbed *handle, uint64_t match_index);

// Unified native conversation renderer (WCV1 binary wire format)
bool winc_embed_open_conversation(WincEmbed *handle, const uint8_t *wire_bytes, size_t wire_len);
bool winc_embed_update_conversation(WincEmbed *handle, const uint8_t *wire_bytes, size_t wire_len);
float winc_embed_conversation_measure_height(WincEmbed *handle, float width);
void winc_embed_conversation_set_scroll_y(WincEmbed *handle, float scroll_y);
void winc_embed_conversation_set_spinner_phase(WincEmbed *handle, float phase);
bool winc_embed_conversation_has_spinner(const WincEmbed *handle);
bool winc_embed_conversation_hscroll(WincEmbed *handle, float dx, float mouse_x, float mouse_y);
char *winc_embed_conversation_hit_context(const WincEmbed *handle, float x, float y);
char *winc_embed_conversation_hovered_code(const WincEmbed *handle);
uint64_t winc_embed_conversation_search_match_count(WincEmbed *handle);
WincRect winc_embed_conversation_search_match_rect(WincEmbed *handle, uint64_t match_index);
int64_t winc_embed_conversation_active_turn_index(const WincEmbed *handle, float probe_y);
float winc_embed_conversation_turn_y(const WincEmbed *handle, const char *turn_id_utf8);
WincRect winc_embed_conversation_turn_prompt_rect(const WincEmbed *handle, const char *turn_id_utf8);

// Status & metadata queries
WincStatus winc_embed_status(const WincEmbed *handle);
WincRect winc_embed_caret_rect(const WincEmbed *handle);

// Newly allocated UTF-8 metadata strings; caller must release via winc_embed_string_free.
char *winc_embed_copy_language_name(const WincEmbed *handle);
char *winc_embed_copy_encoding_name(const WincEmbed *handle);
char *winc_embed_copy_line_ending_name(const WincEmbed *handle);
char *winc_embed_copy_last_error(const WincEmbed *handle);
void winc_embed_string_free(char *ptr);

#ifdef __cplusplus
}
#endif

#endif // WINC_EMBED_H
