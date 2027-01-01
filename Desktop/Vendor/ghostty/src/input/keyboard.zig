const std = @import("std");
const OptionAsAlt = @import("config.zig").OptionAsAlt;

/// Keyboard layouts.
///
/// These aren't heavily used in Ghostty and having a fully comprehensive
/// list is not important. We only need to distinguish between a few
/// different layouts for some nice-to-have features, such as setting a default
/// value for "macos-option-as-alt".
pub const Layout = enum {
    // Unknown, unmapped layout. Ghostty should not make any assumptions
    // about the layout of the keyboard.
    unknown,

    // The remaining should be fairly self-explanatory:
    us_standard,
    us_international,

    /// Map an Apple keyboard layout ID to a value in this enum. The layout
    /// ID can be retrieved using Carbon's TIKeyboardLayoutGetInputSourceProperty
    /// function.
    ///
    /// Even though our layout supports "unknown", we return null if we don't
    /// recognize the layout ID so callers can detect this scenario.
    pub fn mapAppleId(id: []const u8) ?Layout {
        if (std.mem.eql(u8, id, "com.apple.keylayout.US")) {
            return .us_standard;
        } else if (std.mem.eql(u8, id, "com.apple.keylayout.USInternational")) {
            return .us_international;
        }

        return null;
    }

    /// Returns the default macos-option-as-alt value for this layout.
    ///
    /// We apply some heuristics to change the default based on the keyboard
    /// layout if "macos-option-as-alt" is unset. We do this because on most
    /// keyboard layouts, users in a terminal generally expect an input such
    /// as option-b to map to alt-b (backward-word) but macOS by default will
    /// convert it to the codepoint "∫".
    pub fn detectOptionAsAlt(self: Layout) OptionAsAlt {
        return switch (self) {
            // On US standard, the option key is typically used as alt
            // and not as a modifier for other codepoints. For example,
            // option-B = ∫ but usually the user wants alt-B.
            .us_standard,
            .us_international,
            => .true,

            // For layouts we can't identify (e.g. "ABC" or a CJK ASCII input
            // source) also default Option to Alt: in a terminal the common
            // expectation is that Option+F / Option+B move by word (alt-f /
            // alt-b) rather than inserting "ƒ" / "∫". Users who rely on Option
            // to compose characters can override with `macos-option-as-alt`.
            .unknown,
            => .true,
        };
    }
};
