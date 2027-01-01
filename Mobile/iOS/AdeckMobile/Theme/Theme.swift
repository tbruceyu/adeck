import SwiftUI
import UIKit

enum MobileAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var displayName: LocalizedStringKey {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

enum Theme {
    private static func dynamic(
        light: UInt,
        lightAlpha: CGFloat = 1,
        dark: UInt,
        darkAlpha: CGFloat = 1
    ) -> Color {
        Color(uiColor: UIColor { traits in
            if traits.userInterfaceStyle == .dark {
                return UIColor(hex: dark, alpha: darkAlpha)
            }
            return UIColor(hex: light, alpha: lightAlpha)
        })
    }

    // Core Codex + Orca neutral adaptive surfaces
    static let bg = dynamic(light: 0xFFFFFF, dark: 0x0A0A0A)
    static let groupedBg = dynamic(light: 0xF3F4F6, dark: 0x0A0A0A)
    static let groupedCard = dynamic(light: 0xFFFFFF, dark: 0x161618)
    static let groupedCardBorder = dynamic(light: 0x0A0A0A, lightAlpha: 0.045, dark: 0xFFFFFF, darkAlpha: 0.075)
    static let groupedSeparator = dynamic(light: 0x0A0A0A, lightAlpha: 0.065, dark: 0xFFFFFF, darkAlpha: 0.08)
    static let sidebarBg = dynamic(light: 0xFAFAFA, dark: 0x141414)
    static let surface = dynamic(light: 0xFAFAFA, dark: 0x171717)
    static let surfaceDeep = dynamic(light: 0xF5F5F5, dark: 0x0E0E0E)
    static let surfaceRaised = dynamic(light: 0xEFEFEF, dark: 0x242424)
    static let userBubble = dynamic(light: 0xF3F3F3, dark: 0x242424)
    static let composerSurface = dynamic(light: 0xFFFFFF, dark: 0x1C1C1C)
    static let composerBorder = dynamic(light: 0x0A0A0A, lightAlpha: 0.11, dark: 0xFAFAFA, darkAlpha: 0.11)
    static let answerCardSurface = dynamic(light: 0xFFFFFF, dark: 0x262626)
    static let answerCardBorder = dynamic(light: 0x0A0A0A, lightAlpha: 0.18, dark: 0xFFFFFF, darkAlpha: 0.20)
    static let terminalChrome = dynamic(light: 0xF4F4F5, dark: 0x16171A)
    static let codeBg = dynamic(light: 0xF6F8FA, dark: 0x111214)
    static let codeText = dynamic(light: 0x1F2328, dark: 0xE6EAF2)
    static let border = dynamic(light: 0x0A0A0A, lightAlpha: 0.09, dark: 0xFFFFFF, darkAlpha: 0.09)
    static let hairline = dynamic(light: 0x0A0A0A, lightAlpha: 0.07, dark: 0xFFFFFF, darkAlpha: 0.07)
    static let rail = dynamic(light: 0x0A0A0A, lightAlpha: 0.12, dark: 0xFFFFFF, darkAlpha: 0.14)

    // Typography hierarchy
    static let textPrimary = dynamic(light: 0x0A0A0A, dark: 0xFAFAFA)
    static let textSecondary = dynamic(light: 0x525252, dark: 0xA3A3A3)
    static let textTertiary = dynamic(light: 0x737373, dark: 0x737373)

    // Codex monochrome primary actions & Adeck crisp cyan-blue highlight accents
    static let primaryActionFill = dynamic(light: 0x171717, dark: 0xFAFAFA)
    static let primaryActionForeground = dynamic(light: 0xFFFFFF, dark: 0x0A0A0A)
    static let accent = dynamic(light: 0x2485A8, dark: 0x47B8DB)
    static let accentForeground = dynamic(light: 0x1B7B9E, dark: 0x7AE0F5)
    static let accentSolidFill = dynamic(light: 0x1B7B9E, dark: 0x298FB3)
    static let linkBlue = dynamic(light: 0x1B7B9E, dark: 0x7AE0F5)
    static let success = dynamic(light: 0x147638, dark: 0x10B981)
    static let warning = dynamic(light: 0xCA8A04, dark: 0xEAB308)
    static let attention = dynamic(light: 0xEA580C, dark: 0xF97316)
    static let danger = dynamic(light: 0xCF222E, dark: 0xF85149)

    // Unified diff semantics (aligned with Orca & Adeck highlight palette)
    static let diffAdded = dynamic(light: 0x1A7F37, dark: 0x3FB950)
    static let diffRemoved = dynamic(light: 0xCF222E, dark: 0xF85149)
    static let diffAddedBg = dynamic(light: 0xDAFBE1, dark: 0x2EA043, darkAlpha: 0.16)
    static let diffRemovedBg = dynamic(light: 0xFFEBE9, dark: 0xF85149, darkAlpha: 0.14)
    static let diffHunkBg = dynamic(light: 0xE0F4FA, dark: 0x47B8DB, darkAlpha: 0.14)

    // Offline muted tokens
    static let offlineText = dynamic(light: 0x737373, dark: 0x777B84)
    static let offlineTextSecondary = dynamic(light: 0xA3A3A3, dark: 0x565A63)
    static let offlineFill = dynamic(light: 0xF5F5F5, dark: 0x171717)
    static let offlineBorder = dynamic(light: 0xE5E5E5, dark: 0x262626)
    static let offlineIcon = dynamic(light: 0xEFEFEF, dark: 0x141414)

    static let cardRadius: CGFloat = 16
    static let controlRadius: CGFloat = 14
    static let composerRadius: CGFloat = 24
    static let keyRadius: CGFloat = 8

    static let uiFont = "PingFang SC"
}

@MainActor
enum MobileHaptics {
    private static let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private static let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let notificationGenerator = UINotificationFeedbackGenerator()

    static func light() {
        lightImpact.impactOccurred()
        lightImpact.prepare()
    }

    static func medium() {
        mediumImpact.impactOccurred()
        mediumImpact.prepare()
    }

    static func selection() {
        selectionGenerator.selectionChanged()
        selectionGenerator.prepare()
    }

    static func success() {
        notificationGenerator.notificationOccurred(.success)
        notificationGenerator.prepare()
    }

    static func warning() {
        notificationGenerator.notificationOccurred(.warning)
        notificationGenerator.prepare()
    }

    static func error() {
        notificationGenerator.notificationOccurred(.error)
        notificationGenerator.prepare()
    }
}

enum MobileToastStyle: Equatable, Sendable {
    case success
    case info
    case warning
    case error

    var iconName: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    var tint: Color {
        switch self {
        case .success: Theme.success
        case .info: Theme.accent
        case .warning: Theme.warning
        case .error: Theme.danger
        }
    }
}

extension UIColor {
    convenience init(hex: UInt, alpha: CGFloat = 1) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

extension Color {
    init(hex: UInt, alpha: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: alpha
        )
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    var busy = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let opacity: Double = if !isEnabled {
            0.45
        } else if busy || configuration.isPressed {
            0.75
        } else {
            1.0
        }
        return configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Theme.primaryActionForeground.opacity(isEnabled ? 1.0 : 0.75))
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(Theme.primaryActionFill.opacity(opacity))
            .clipShape(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
    }
}

struct ErrorBannerView: View {
    let message: String
    var retryTitle: LocalizedStringKey = "Retry"
    var onRetry: (() -> Void)?
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.danger)
            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if let onRetry {
                Button(retryTitle, action: onRetry)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .buttonStyle(.plain)
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Dismiss"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.danger.opacity(0.14))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.danger.opacity(0.35), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct IconTile: View {
    let systemName: String
    var size: CGFloat = 48
    var cornerRadius: CGFloat = 14
    var color: Color = Theme.accent
    var fill: Color = Theme.surfaceRaised
    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.44, weight: .medium))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(fill)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct CardBackground: ViewModifier {
    var fill: Color = Theme.surface
    var stroke: Color = Theme.border
    var cornerRadius: CGFloat = Theme.cardRadius
    func body(content: Content) -> some View {
        content
            .background(fill)
            .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).stroke(stroke, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

extension View {
    func card(fill: Color = Theme.surface, stroke: Color = Theme.border, cornerRadius: CGFloat = Theme.cardRadius) -> some View {
        modifier(CardBackground(fill: fill, stroke: stroke, cornerRadius: cornerRadius))
    }
}
