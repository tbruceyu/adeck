import SwiftUI
import UIKit

enum BotIconStyle: Sendable {
    case monochrome
    case branded
}

/// Caches rasterized branded `BotIcon` bitmaps per `(sizeTenths, scale)` so
/// scrolling Bot transcripts never redraw 7 CoreGraphics paths & 5 gradients
/// on every visible assistant message bubble header.
@MainActor
private enum BotBrandedIconCache {
    private static var cache: [String: UIImage] = [:]

    static func image(size: CGFloat, displayScale: CGFloat) -> UIImage? {
        let clampedScale = max(1, min(displayScale, 3))
        let key = "\(Int((size * 10).rounded()))@\(Int((clampedScale * 10).rounded()))"
        if let hit = cache[key] {
            return hit
        }
        let renderer = ImageRenderer(content: BotIconCanvas(size: size, style: .branded))
        renderer.scale = clampedScale
        guard let rendered = renderer.uiImage else { return nil }
        if cache.count >= 24 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = rendered
        return rendered
    }
}

/// Simplified vector adaptation of the Adeck robot app icon used globally for Bots.
struct BotIcon: View {
    var size: CGFloat = 20
    var style: BotIconStyle = .branded

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if style == .branded,
           size <= 32,
           let cached = BotBrandedIconCache.image(size: size, displayScale: displayScale) {
            Image(uiImage: cached)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            BotIconCanvas(size: size, style: style)
        }
    }
}

private struct BotIconCanvas: View {
    let size: CGFloat
    let style: BotIconStyle

    var body: some View {
        Canvas { context, canvasSize in
            let s = min(canvasSize.width, canvasSize.height) / 24.0
            let ox = (canvasSize.width - 24.0 * s) / 2.0
            let oy = (canvasSize.height - 24.0 * s) / 2.0

            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: ox + x * s, y: oy + y * s)
            }

            func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: ox + x * s, y: oy + y * s, width: w * s, height: h * s)
            }

            let antennaBall = Path(ellipseIn: rect(10.35, 1.35, 3.3, 3.3))
            var antennaStem = Path()
            antennaStem.move(to: pt(12.0, 4.35))
            antennaStem.addLine(to: pt(12.0, 7.0))

            let leftEar = Path(
                roundedRect: rect(1.3, 11.4, 2.5, 5.5),
                cornerRadius: 1.25 * s,
                style: .continuous
            )
            let rightEar = Path(
                roundedRect: rect(20.2, 11.4, 2.5, 5.5),
                cornerRadius: 1.25 * s,
                style: .continuous
            )

            let headRect = rect(3.4, 6.7, 17.2, 14.3)
            let headOuter = Path(roundedRect: headRect, cornerRadius: 5.5 * s, style: .continuous)

            let visorRect = rect(6.0, 9.4, 12.0, 8.9)
            let visorPath = Path(roundedRect: visorRect, cornerRadius: 2.8 * s, style: .continuous)

            switch style {
            case .monochrome:
                context.fill(antennaBall, with: .foreground)
                context.stroke(
                    antennaStem,
                    with: .foreground,
                    style: StrokeStyle(lineWidth: max(1.15, 1.55 * s), lineCap: .round)
                )
                context.fill(leftEar, with: .foreground)
                context.fill(rightEar, with: .foreground)

                var headFrame = Path()
                headFrame.addPath(headOuter)
                headFrame.addPath(visorPath)
                context.fill(headFrame, with: .foreground, style: FillStyle(eoFill: true))

                let promptStroke = StrokeStyle(
                    lineWidth: max(1.1, (size >= 24 ? 1.4 : 1.55) * s),
                    lineCap: .round,
                    lineJoin: .round
                )
                context.stroke(
                    Self.promptPath(pt: pt, detailed: size >= 24),
                    with: .foreground,
                    style: promptStroke
                )

            case .branded:
                let shellGradient = Gradient(colors: [
                    Color(red: 0.84, green: 0.95, blue: 1.0),
                    Color(red: 0.56, green: 0.78, blue: 1.0),
                    Color(red: 0.39, green: 0.60, blue: 0.95),
                ])
                let earGradient = Gradient(colors: [
                    Color(red: 0.74, green: 0.90, blue: 1.0),
                    Color(red: 0.43, green: 0.64, blue: 0.96),
                ])
                let antennaGradient = Gradient(colors: [
                    Color(red: 0.88, green: 0.97, blue: 1.0),
                    Color(red: 0.46, green: 0.78, blue: 1.0),
                ])
                let visorGradient = Gradient(colors: [
                    Color(red: 0.11, green: 0.15, blue: 0.25),
                    Color(red: 0.06, green: 0.09, blue: 0.16),
                ])
                let terminalGreen = Color(red: 0.48, green: 0.95, blue: 0.48)

                context.stroke(
                    antennaStem,
                    with: .linearGradient(
                        antennaGradient,
                        startPoint: pt(12, 4.3),
                        endPoint: pt(12, 7.0)
                    ),
                    style: StrokeStyle(lineWidth: max(1.15, 1.55 * s), lineCap: .round)
                )
                context.fill(
                    antennaBall,
                    with: .radialGradient(
                        antennaGradient,
                        center: pt(11.4, 2.4),
                        startRadius: 0.2 * s,
                        endRadius: 2.2 * s
                    )
                )

                context.fill(
                    leftEar,
                    with: .linearGradient(earGradient, startPoint: pt(2.5, 11.4), endPoint: pt(2.5, 16.9))
                )
                context.fill(
                    rightEar,
                    with: .linearGradient(earGradient, startPoint: pt(21.5, 11.4), endPoint: pt(21.5, 16.9))
                )

                context.fill(
                    headOuter,
                    with: .linearGradient(shellGradient, startPoint: pt(12, 6.7), endPoint: pt(12, 21.0))
                )
                context.stroke(
                    headOuter,
                    with: .color(Color.white.opacity(0.32)),
                    lineWidth: max(0.5, 0.55 * s)
                )

                context.fill(
                    visorPath,
                    with: .linearGradient(visorGradient, startPoint: pt(12, 9.4), endPoint: pt(12, 18.3))
                )

                let sheenRect = rect(7.0, 10.0, 10.0, 2.0)
                let sheenPath = Path(roundedRect: sheenRect, cornerRadius: 1.0 * s, style: .continuous)
                context.fill(sheenPath, with: .color(Color.white.opacity(0.08)))

                let promptStroke = StrokeStyle(
                    lineWidth: max(1.05, (size >= 24 ? 1.35 : 1.55) * s),
                    lineCap: .round,
                    lineJoin: .round
                )
                context.stroke(
                    Self.promptPath(pt: pt, detailed: size >= 24),
                    with: .color(terminalGreen),
                    style: promptStroke
                )
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private static func promptPath(
        pt: (CGFloat, CGFloat) -> CGPoint,
        detailed: Bool
    ) -> Path {
        var path = Path()
        if detailed {
            // Left eye: '>'
            path.move(to: pt(8.0, 11.7))
            path.addLine(to: pt(10.1, 13.3))
            path.addLine(to: pt(8.0, 14.9))

            // Mouth: '_'
            path.move(to: pt(10.8, 16.3))
            path.addLine(to: pt(13.2, 16.3))

            // Right eye: '$'
            path.move(to: pt(15.85, 12.1))
            path.addCurve(
                to: pt(14.1, 12.55),
                control1: pt(15.4, 11.55),
                control2: pt(14.1, 11.65)
            )
            path.addCurve(
                to: pt(15.85, 14.1),
                control1: pt(14.1, 13.35),
                control2: pt(15.85, 13.25)
            )
            path.addCurve(
                to: pt(14.0, 14.65),
                control1: pt(15.85, 15.0),
                control2: pt(14.5, 15.1)
            )
            path.move(to: pt(14.95, 11.2))
            path.addLine(to: pt(14.95, 15.35))
        } else {
            // Compact '>_' optimized for small icons.
            path.move(to: pt(8.3, 11.9))
            path.addLine(to: pt(10.8, 13.85))
            path.addLine(to: pt(8.3, 15.8))

            path.move(to: pt(12.2, 15.8))
            path.addLine(to: pt(15.6, 15.8))
        }
        return path
    }
}

/// Visual identity palette and iconography for Bots, aligned with macOS
/// `AdeckDaemonBotVisualStyle` and `Theme.accent` for crisp light/dark adaptation.
enum BotVisualStyle {
    private static func adaptive(light: UInt, dark: UInt) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light)
        })
    }

    private static let assistantColor = adaptive(light: 0x5560E6, dark: 0x707AF8)
    private static let devopsColor = adaptive(light: 0x168A7B, dark: 0x24B5A3)
    private static let customPalette: [Color] = [
        adaptive(light: 0x5560E6, dark: 0x707AF8),
        adaptive(light: 0x168A7B, dark: 0x24B5A3),
        adaptive(light: 0xC96628, dark: 0xE68545),
        adaptive(light: 0x8F4ED4, dark: 0xAF74F0),
        adaptive(light: 0x2485A8, dark: 0x47B8DB),
        adaptive(light: 0xBD427B, dark: 0xDF669E),
        adaptive(light: 0x2A8A4E, dark: 0x3FBD6E),
    ]

    static func accentColor(for botID: String) -> Color {
        switch botID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "assistant":
            return assistantColor
        case "coder":
            return Theme.accent
        case "devops":
            return devopsColor
        default:
            var hash: UInt64 = 14_695_981_039_346_656_037
            for byte in botID.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            return customPalette[Int(hash % UInt64(customPalette.count))]
        }
    }

    static func symbolName(for botID: String) -> String? {
        switch botID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "assistant":
            return "sparkles"
        case "coder":
            return "chevron.left.forwardslash.chevron.right"
        case "devops":
            return "server.rack"
        default:
            return nil
        }
    }

    static func monogram(for profile: RemoteBotProfile) -> String {
        let effective = profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !effective.isEmpty else { return "B" }
        let words = effective.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" })
        if words.count >= 2,
           let first = words[0].first,
           let second = words[1].first,
           first.isASCII && second.isASCII {
            return String([first, second]).uppercased()
        }
        return String(effective.prefix(1)).uppercased()
    }
}

/// Rounded-square themed Bot avatar badge (visually distinct from circular user
/// account avatars and circular Agent status dots).
struct BotAvatarBadge: View {
    let profile: RemoteBotProfile
    var size: CGFloat = 24
    var isRunning: Bool = false
    var hasAttention: Bool = false
    var ringColor: Color = Theme.sidebarBg

    private var accent: Color {
        BotVisualStyle.accentColor(for: profile.id)
    }

    var body: some View {
        let cornerRadius = max(5, size * 0.28)
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [accent, accent.opacity(0.78)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: size, height: size)
                .overlay {
                    if let symbol = BotVisualStyle.symbolName(for: profile.id) {
                        Image(systemName: symbol)
                            .font(.system(size: size * 0.48, weight: .semibold))
                            .foregroundStyle(.white)
                    } else {
                        Text(BotVisualStyle.monogram(for: profile))
                            .font(.system(size: size * 0.46, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
                )

            if hasAttention || isRunning {
                let dotSize = max(6.5, size * 0.30)
                Circle()
                    .fill(hasAttention ? Theme.attention : Theme.success)
                    .frame(width: dotSize, height: dotSize)
                    .overlay(
                        Circle()
                            .strokeBorder(ringColor, lineWidth: 1.4)
                    )
                    .offset(x: 2, y: 2)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
