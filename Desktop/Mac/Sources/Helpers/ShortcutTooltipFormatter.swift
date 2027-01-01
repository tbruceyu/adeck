#if os(macOS)
import AppKit
import SwiftUI

/// Formats action tooltips with their wired keyboard shortcut in a single canonical
/// style (`"<Action> (<Shortcut>)"`), supporting both fixed AppKit/SwiftUI bindings
/// and dynamic Ghostty-configurable keybinds.
enum ShortcutTooltipFormatter {
    /// Combines a localized action title with an optional formatted shortcut string.
    /// Returns `title` unchanged when `shortcut` is empty or already present in `title`.
    nonisolated static func tooltip(_ title: String, shortcut: String?) -> String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawShortcut = shortcut?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawShortcut.isEmpty else {
            return trimmedTitle
        }
        if trimmedTitle.contains("(\(rawShortcut))") {
            return trimmedTitle
        }
        return "\(trimmedTitle) (\(rawShortcut))"
    }

    /// Formats a tooltip using the user's currently configured Ghostty keybinding for
    /// `ghosttyAction` (falling back to `fallback` only before Ghostty config is ready).
    /// When Ghostty config is ready and the user explicitly unbound the action, omits
    /// the shortcut so tooltips never advertise an inactive binding.
    @MainActor static func tooltip(
        _ title: String,
        ghosttyAction: String,
        fallback: String? = nil,
        config: Ghostty.Config? = nil
    ) -> String {
        tooltip(
            title,
            shortcut: shortcutDisplay(
                forGhosttyAction: ghosttyAction,
                fallback: fallback,
                config: config
            )
        )
    }

    @MainActor static func shortcutDisplay(
        forGhosttyAction action: String,
        fallback: String? = nil,
        config: Ghostty.Config? = nil
    ) -> String? {
        if let config {
            return config.keyboardShortcut(for: action)?.description
        }
        if let delegate = NSApp.delegate as? AppDelegate,
           delegate.ghostty.readiness == .ready {
            return delegate.ghostty.config.keyboardShortcut(for: action)?.description
        }
        return fallback
    }
}
#endif
