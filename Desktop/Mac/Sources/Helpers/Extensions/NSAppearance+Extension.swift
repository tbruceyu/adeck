import AppKit

extension NSAppearance {
    /// Returns true if the appearance is some kind of dark.
    var isDark: Bool {
        return name.rawValue.lowercased().contains("dark")
    }

    /// Initialize a desired NSAppearance for the Ghostty configuration.
    convenience init?(ghosttyConfig config: Ghostty.Config) {
        guard let theme = config.windowTheme else { return nil }
        switch theme {
        case "dark":
            self.init(named: .darkAqua)

        case "light":
            self.init(named: .aqua)

        case "auto":
            let color = NSColor(config.backgroundColor)
            if color.isLightColor {
                self.init(named: .aqua)
            } else {
                self.init(named: .darkAqua)
            }

        default:
            return nil
        }
    }

    /// Appearance for app-owned chrome that should match the terminal.
    /// Explicit `window-theme` dark/light/auto wins. `system` (the usual
    /// default) follows the configured terminal background so isolated
    /// preview windows do not flip to macOS light mode.
    static func matchingTerminal(
        config: Ghostty.Config,
        preferredDark: Bool? = nil
    ) -> NSAppearance {
        if let appearance = NSAppearance(ghosttyConfig: config) {
            return appearance
        }
        if let isLight = config.explicitBackgroundIsLight {
            return namedAqua(dark: !isLight)
        }
        if let preferredDark {
            return namedAqua(dark: preferredDark)
        }
        return namedAqua(dark: true)
    }

    private static func namedAqua(dark: Bool) -> NSAppearance {
        NSAppearance(named: dark ? .darkAqua : .aqua)
            ?? NSAppearance(named: .darkAqua)!
    }
}
