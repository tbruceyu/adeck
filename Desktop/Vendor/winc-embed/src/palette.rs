//! Dark (`WINC_NIGHT`) and light (`WINC_DAY`) color palettes matching upstream Winc.

use winc_render::Color;
use winc_syntax::TokenKind;

/// Default Adeck dark terminal background (`#282C34`) used when no explicit
/// terminal theme background override is provided.
pub const DEFAULT_DARK_THEME_BG_RGB: u32 = 0x282C34;
/// Default Adeck light surface background (`#FFFFFF`) used when no explicit
/// light terminal theme background override is provided.
pub const DEFAULT_LIGHT_THEME_BG_RGB: u32 = 0xFFFFFF;

/// Linearly blends two 24-bit sRGB colors (`0xRRGGBB`) by factor `t` in `[0, 1]`.
pub fn mix_rgb(a: u32, b: u32, t: f32) -> u32 {
    let t = t.clamp(0.0, 1.0);
    let ar = ((a >> 16) & 0xFF) as f32;
    let ag = ((a >> 8) & 0xFF) as f32;
    let ab = (a & 0xFF) as f32;
    let br = ((b >> 16) & 0xFF) as f32;
    let bg = ((b >> 8) & 0xFF) as f32;
    let bb = (b & 0xFF) as f32;
    let r = (ar * (1.0 - t) + br * t).round().clamp(0.0, 255.0) as u32;
    let g = (ag * (1.0 - t) + bg * t).round().clamp(0.0, 255.0) as u32;
    let bl = (ab * (1.0 - t) + bb * t).round().clamp(0.0, 255.0) as u32;
    (r << 16) | (g << 8) | bl
}

/// Relative sRGB perceptual luminance in `[0, 1]`.
pub fn rgb_luma(rgb: u32) -> f32 {
    let r = ((rgb >> 16) & 0xFF) as f32 / 255.0;
    let g = ((rgb >> 8) & 0xFF) as f32 / 255.0;
    let b = (rgb & 0xFF) as f32 / 255.0;
    0.2126 * r + 0.7152 * g + 0.0722 * b
}

/// Returns `true` when `rgb` is perceptually light.
pub fn rgb_is_light(rgb: u32) -> bool {
    rgb_luma(rgb) >= 0.5
}

/// Resolves the canonical Option A surface background matching `dark`, honoring
/// `custom_bg_rgb` only when its polarity agrees with `dark`.
pub fn resolve_surface_bg(dark: bool, custom_bg_rgb: Option<u32>) -> u32 {
    if let Some(rgb) = custom_bg_rgb
        && rgb_is_light(rgb) != dark
    {
        return rgb;
    }
    if dark {
        DEFAULT_DARK_THEME_BG_RGB
    } else {
        DEFAULT_LIGHT_THEME_BG_RGB
    }
}

/// Color shades used for one kind of diff change (added, deleted, or modified).
#[derive(Debug, Clone, Copy)]
pub struct DiffShade {
    pub line: Color,
    pub word: Color,
    pub edge: Color,
    pub ribbon: Color,
    pub gutter_text: Color,
}

/// Complete theme palette for single-file, diff, and native Winc preview rendering.
#[derive(Debug, Clone, Copy)]
#[allow(dead_code)]
pub struct Palette {
    pub dark: bool,
    pub frame_bg: Color,
    pub background: Color,
    pub popup_bg: Color,
    pub gutter_bg: Color,
    pub gutter_text: Color,
    pub gutter_active: Color,
    pub divider: Color,
    pub active_line: Color,
    pub selection: Color,
    pub selection_inactive: Color,
    pub caret: Color,
    pub accent: Color,
    pub accent_fill: Color,
    pub preedit_bg: Color,
    pub preedit_underline: Color,
    pub search_match: Color,
    pub search_current: Color,
    pub search_current_border: Color,
    pub line_highlight_bg: Color,
    pub line_highlight_gutter: Color,
    pub line_highlight_edge: Color,
    pub line_highlight_border: Color,
    pub line_highlight_gutter_text: Color,
    pub fold_bg: Color,
    pub fold_text: Color,
    pub fold_border: Color,
    pub scrollbar_thumb: Color,
    pub scrollbar_track: Color,
    pub text: Color,
    pub text_muted: Color,
    pub text_dim: Color,
    pub hover: Color,
    pub border: Color,
    pub checker_a: Color,
    pub checker_b: Color,
    pub diff_added: DiffShade,
    pub diff_deleted: DiffShade,
    pub diff_modified: DiffShade,
    pub syntax_text: Color,
    pub syntax_keyword: Color,
    pub syntax_builtin: Color,
    pub syntax_string: Color,
    pub syntax_number: Color,
    pub syntax_comment: Color,
    pub syntax_function: Color,
    pub syntax_decorator: Color,
    pub syntax_property: Color,
    pub error: Color,
    pub warning: Color,
}

impl Palette {
    /// Returns the dark or light palette matching macOS appearance.
    pub fn for_theme(dark: bool) -> Self {
        Self::for_theme_with_bg(dark, None)
    }

    /// Returns the dark or light palette derived from the active terminal theme
    /// background (`custom_bg_rgb`, Option A surface matching).
    pub fn for_theme_with_bg(dark: bool, custom_bg_rgb: Option<u32>) -> Self {
        let base_rgb = resolve_surface_bg(dark, custom_bg_rgb);
        let mut pal = if dark { Self::dark() } else { Self::light() };
        let luma = rgb_luma(base_rgb);
        if dark {
            let frame_rgb = if luma < 0.04 {
                mix_rgb(base_rgb, 0xFFFFFF, 0.03)
            } else {
                mix_rgb(base_rgb, 0x000000, 0.16)
            };
            let popup_rgb = mix_rgb(base_rgb, 0xFFFFFF, 0.06);
            let text_rgb = 0xE6EAF2;
            let muted_rgb = mix_rgb(text_rgb, base_rgb, 0.36);
            let dim_rgb = mix_rgb(text_rgb, base_rgb, 0.56);
            let gutter_text_rgb = mix_rgb(muted_rgb, base_rgb, 0.44);
            pal.frame_bg = Color::hex(frame_rgb);
            pal.background = Color::hex(base_rgb);
            pal.gutter_bg = Color::hex(base_rgb);
            pal.popup_bg = Color::hex(popup_rgb);
            pal.fold_bg = Color::hex(popup_rgb);
            pal.checker_a = Color::hex(popup_rgb);
            pal.checker_b = Color::hex(base_rgb);
            pal.text = Color::hex(text_rgb);
            pal.text_muted = Color::hex(muted_rgb);
            pal.text_dim = Color::hex(dim_rgb);
            pal.fold_text = Color::hex(muted_rgb);
            pal.gutter_text = Color::hex(gutter_text_rgb);
            pal.gutter_active = Color::hex(mix_rgb(text_rgb, base_rgb, 0.22));
            pal.syntax_text = Color::hex(text_rgb);
        } else {
            let frame_rgb = mix_rgb(base_rgb, 0x000000, 0.06);
            let popup_rgb = if luma > 0.96 {
                0xFFFFFF
            } else {
                mix_rgb(base_rgb, 0xFFFFFF, 0.65)
            };
            let fold_rgb = mix_rgb(base_rgb, 0x000000, 0.04);
            let checker_a_rgb = mix_rgb(base_rgb, 0x000000, 0.06);
            let text_rgb = 0x1F2328;
            let muted_rgb = mix_rgb(text_rgb, base_rgb, 0.36);
            let dim_rgb = mix_rgb(text_rgb, base_rgb, 0.54);
            pal.frame_bg = Color::hex(frame_rgb);
            pal.background = Color::hex(base_rgb);
            pal.gutter_bg = Color::hex(base_rgb);
            pal.popup_bg = Color::hex(popup_rgb);
            pal.fold_bg = Color::hex(fold_rgb);
            pal.checker_a = Color::hex(checker_a_rgb);
            pal.checker_b = Color::hex(base_rgb);
            pal.text = Color::hex(text_rgb);
            pal.text_muted = Color::hex(muted_rgb);
            pal.text_dim = Color::hex(dim_rgb);
            pal.fold_text = Color::hex(muted_rgb);
            pal.gutter_text = Color::hex(dim_rgb);
            pal.gutter_active = Color::hex(muted_rgb);
            pal.syntax_text = Color::hex(text_rgb);
        }
        pal
    }

    /// Upstream `WINC_NIGHT` palette.
    pub fn dark() -> Self {
        Self {
            dark: true,
            frame_bg: Color::hex(0x15171C),
            background: Color::hex(0x1B1E24),
            popup_bg: Color::hex(0x23272E),
            gutter_bg: Color::hex(0x1B1E24),
            gutter_text: Color::hex(0x4E5562),
            gutter_active: Color::hex(0xA9B0BC),
            divider: Color::hex(0xFFFFFF).alpha(0.08),
            active_line: Color::hex(0xFFFFFF).alpha(0.04),
            selection: Color::hex(0x1E4252),
            selection_inactive: Color::hex(0x8899B0).alpha(0.22),
            caret: Color::hex(0x7AE0F5),
            accent: Color::hex(0x47B8DB),
            accent_fill: Color::hex(0x298FB3),
            preedit_bg: Color::hex(0x47B8DB).alpha(0.14),
            preedit_underline: Color::hex(0x7AE0F5),
            search_match: Color::hex(0xE2BA6A).alpha(0.24),
            search_current: Color::hex(0xF5A623).alpha(0.56),
            search_current_border: Color::hex(0xFFBD4A).alpha(0.95),
            line_highlight_bg: Color::hex(0xE2BA6A).alpha(0.14),
            line_highlight_gutter: Color::hex(0xE2BA6A).alpha(0.22),
            line_highlight_edge: Color::hex(0xF5B942).alpha(0.95),
            line_highlight_border: Color::hex(0xF5B942).alpha(0.36),
            line_highlight_gutter_text: Color::hex(0xF7CD74),
            fold_bg: Color::hex(0x23272E),
            fold_text: Color::hex(0x959CA8),
            fold_border: Color::hex(0xFFFFFF).alpha(0.09),
            scrollbar_thumb: Color::hex(0xC8D0DC).alpha(0.24),
            scrollbar_track: Color::hex(0x000000).alpha(0.0),
            text: Color::hex(0xD4D8DF),
            text_muted: Color::hex(0x959CA8),
            text_dim: Color::hex(0x656C78),
            hover: Color::hex(0xFFFFFF).alpha(0.06),
            border: Color::hex(0xFFFFFF).alpha(0.08),
            checker_a: Color::hex(0x23272F),
            checker_b: Color::hex(0x1B1E24),
            diff_added: DiffShade {
                line: Color::hex(0x2EA043).alpha(0.17),
                word: Color::hex(0x3FB950).alpha(0.36),
                edge: Color::hex(0x3FB950).alpha(0.85),
                ribbon: Color::hex(0x2EA043).alpha(0.22),
                gutter_text: Color::hex(0x56D364),
            },
            diff_deleted: DiffShade {
                line: Color::hex(0xF85149).alpha(0.16),
                word: Color::hex(0xF85149).alpha(0.36),
                edge: Color::hex(0xF85149).alpha(0.85),
                ribbon: Color::hex(0xF85149).alpha(0.20),
                gutter_text: Color::hex(0xFF7B72),
            },
            diff_modified: DiffShade {
                line: Color::hex(0x47B8DB).alpha(0.14),
                word: Color::hex(0x47B8DB).alpha(0.32),
                edge: Color::hex(0x47B8DB).alpha(0.85),
                ribbon: Color::hex(0x47B8DB).alpha(0.20),
                gutter_text: Color::hex(0x7AE0F5),
            },
            syntax_text: Color::hex(0xD4D8DF),
            syntax_keyword: Color::hex(0xD7915C),
            syntax_builtin: Color::hex(0x6DDAD6),
            syntax_string: Color::hex(0x75B18B),
            syntax_number: Color::hex(0xC28EC4),
            syntax_comment: Color::hex(0x7F8796),
            syntax_function: Color::hex(0x6FB7F0),
            syntax_decorator: Color::hex(0xE4CF7A),
            syntax_property: Color::hex(0xF9AEB9),
            error: Color::hex(0xF07F7F),
            warning: Color::hex(0xE2BA6A),
        }
    }

    /// Upstream `WINC_DAY` palette.
    pub fn light() -> Self {
        Self {
            dark: false,
            frame_bg: Color::hex(0xE9EBEF),
            background: Color::hex(0xFBFBFC),
            popup_bg: Color::hex(0xFFFFFF),
            gutter_bg: Color::hex(0xFBFBFC),
            gutter_text: Color::hex(0xA4AAB5),
            gutter_active: Color::hex(0x5A606B),
            divider: Color::hex(0x000000).alpha(0.08),
            active_line: Color::hex(0x000000).alpha(0.03),
            selection: Color::hex(0xCAEAF4),
            selection_inactive: Color::hex(0x8899B0).alpha(0.20),
            caret: Color::hex(0x1B7B9E),
            accent: Color::hex(0x1B7B9E),
            accent_fill: Color::hex(0x1B7B9E),
            preedit_bg: Color::hex(0x2485A8).alpha(0.10),
            preedit_underline: Color::hex(0x1B7B9E),
            search_match: Color::hex(0xE5A00D).alpha(0.24),
            search_current: Color::hex(0xF59E0B).alpha(0.48),
            search_current_border: Color::hex(0xD97706).alpha(0.95),
            line_highlight_bg: Color::hex(0xF5B942).alpha(0.18),
            line_highlight_gutter: Color::hex(0xF5B942).alpha(0.28),
            line_highlight_edge: Color::hex(0xD98A00).alpha(0.95),
            line_highlight_border: Color::hex(0xD98A00).alpha(0.38),
            line_highlight_gutter_text: Color::hex(0x8F5600),
            fold_bg: Color::hex(0xF1F3F6),
            fold_text: Color::hex(0x5C6370),
            fold_border: Color::hex(0x000000).alpha(0.08),
            scrollbar_thumb: Color::hex(0x505864).alpha(0.28),
            scrollbar_track: Color::hex(0x000000).alpha(0.0),
            text: Color::hex(0x24272E),
            text_muted: Color::hex(0x5C6370),
            text_dim: Color::hex(0x9AA0AB),
            hover: Color::hex(0x000000).alpha(0.05),
            border: Color::hex(0x000000).alpha(0.08),
            checker_a: Color::hex(0xECEDF0),
            checker_b: Color::hex(0xFBFBFC),
            diff_added: DiffShade {
                line: Color::hex(0x22863A).alpha(0.13),
                word: Color::hex(0x22863A).alpha(0.28),
                edge: Color::hex(0x22863A).alpha(0.85),
                ribbon: Color::hex(0x22863A).alpha(0.18),
                gutter_text: Color::hex(0x1E7E34),
            },
            diff_deleted: DiffShade {
                line: Color::hex(0xD73A49).alpha(0.13),
                word: Color::hex(0xD73A49).alpha(0.28),
                edge: Color::hex(0xD73A49).alpha(0.85),
                ribbon: Color::hex(0xD73A49).alpha(0.18),
                gutter_text: Color::hex(0xCB2431),
            },
            diff_modified: DiffShade {
                line: Color::hex(0x2485A8).alpha(0.11),
                word: Color::hex(0x2485A8).alpha(0.25),
                edge: Color::hex(0x2485A8).alpha(0.85),
                ribbon: Color::hex(0x2485A8).alpha(0.16),
                gutter_text: Color::hex(0x1B7B9E),
            },
            syntax_text: Color::hex(0x24272E),
            syntax_keyword: Color::hex(0xA43E3A),
            syntax_builtin: Color::hex(0x156686),
            syntax_string: Color::hex(0x1D691A),
            syntax_number: Color::hex(0x58309D),
            syntax_comment: Color::hex(0x6B717D),
            syntax_function: Color::hex(0x0A59CA),
            syntax_decorator: Color::hex(0x574504),
            syntax_property: Color::hex(0x7E2166),
            error: Color::hex(0xC2373A),
            warning: Color::hex(0x9A6200),
        }
    }

    /// Maps a `winc_syntax::TokenKind` to its exact Winc palette color.
    pub fn token(&self, kind: TokenKind) -> Color {
        match kind {
            TokenKind::Text => self.syntax_text,
            TokenKind::Keyword => self.syntax_keyword,
            TokenKind::Builtin | TokenKind::Type => self.syntax_builtin,
            TokenKind::String => self.syntax_string,
            TokenKind::Escape => self.syntax_number,
            TokenKind::Number => self.syntax_number,
            TokenKind::Comment | TokenKind::Separator => self.syntax_comment,
            TokenKind::Function => self.syntax_function,
            TokenKind::Decorator => self.syntax_decorator,
            TokenKind::Property | TokenKind::Attribute => self.syntax_property,
            TokenKind::Variable => self.syntax_text,
            TokenKind::Tag => self.syntax_keyword,
            TokenKind::Heading => self.syntax_function,
            TokenKind::Emphasis => self.syntax_string,
            TokenKind::Strong => self.syntax_keyword,
            TokenKind::Link => self.accent,
            TokenKind::Inserted => self.diff_added.gutter_text,
            TokenKind::Deleted => self.diff_deleted.gutter_text,
            TokenKind::Warning => self.warning,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolve_surface_bg_honors_polarity_and_defaults_to_terminal_theme() {
        assert_eq!(resolve_surface_bg(true, None), DEFAULT_DARK_THEME_BG_RGB);
        assert_eq!(resolve_surface_bg(false, None), DEFAULT_LIGHT_THEME_BG_RGB);
        assert_eq!(resolve_surface_bg(true, Some(0x1A1B26)), 0x1A1B26);
        assert_eq!(resolve_surface_bg(false, Some(0xEFF1F5)), 0xEFF1F5);
        // Mismatched polarity falls back cleanly.
        assert_eq!(resolve_surface_bg(true, Some(0xFFFFFF)), DEFAULT_DARK_THEME_BG_RGB);
        assert_eq!(resolve_surface_bg(false, Some(0x282C34)), DEFAULT_LIGHT_THEME_BG_RGB);
    }

    #[test]
    fn palette_for_theme_with_bg_derives_cohesive_surface_ladder() {
        let dark = Palette::for_theme_with_bg(true, Some(0x282C34));
        assert_eq!(dark.background, Color::hex(0x282C34));
        assert_eq!(dark.gutter_bg, Color::hex(0x282C34));
        assert_ne!(dark.frame_bg, dark.background);
        assert_ne!(dark.popup_bg, dark.background);

        let pitch_black = Palette::for_theme_with_bg(true, Some(0x000000));
        assert_eq!(pitch_black.background, Color::hex(0x000000));
        assert_ne!(pitch_black.frame_bg, Color::hex(0x000000));

        let light = Palette::for_theme_with_bg(false, Some(0xEFF1F5));
        assert_eq!(light.background, Color::hex(0xEFF1F5));
        assert_eq!(light.gutter_bg, Color::hex(0xEFF1F5));
        assert_ne!(light.frame_bg, light.background);
    }
}
