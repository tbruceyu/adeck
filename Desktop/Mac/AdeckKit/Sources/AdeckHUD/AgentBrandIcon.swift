import AppKit
import AdeckCore
import SwiftUI

/// Crisp, transparent-background brand icon for AI coding agents (Claude
/// starburst, OpenAI/Codex interlocking blossom, Cursor isometric cube,
/// Gemini gradient sparkle, Trae mark, OpenCode frame, etc.).
public struct AgentBrandIcon: View {
    public let source: String
    public var size: CGFloat = 18
    public var fallbackColor: Color?
    public var status: AgentStatus?
    public var isRunning: Bool = false

    public init(
        source: String,
        size: CGFloat = 18,
        fallbackColor: Color? = nil,
        status: AgentStatus? = nil,
        isRunning: Bool = false
    ) {
        self.source = source
        self.size = size
        self.fallbackColor = fallbackColor
        self.status = status
        self.isRunning = isRunning
    }

    public nonisolated static func canonicalSource(for source: String) -> String {
        switch source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude", "claude-code":
            return "claude"
        case "codex", "openai":
            return "codex"
        case "cursor", "cursor-cli", "cursor-agent":
            return "cursor"
        case "gemini":
            return "gemini"
        case "agy", "google-antigravity", "antigravity-cli", "antigravity":
            return "antigravity"
        case "trae", "traecn", "traecli", "trae-cli", "traex":
            return "trae"
        case "opencode":
            return "opencode"
        case "windsurf", "windsurf-cascade", "cascade":
            return "windsurf"
        case "amp", "ampcode", "sourcegraph-amp":
            return "amp"
        case "auggie", "augment", "augment-cli", "augment-code":
            return "auggie"
        case "goose", "goose-cli", "block-goose":
            return "goose"
        case "crush", "charm-crush":
            return "crush"
        case "aider", "aider-chat":
            return "aider"
        case "copilot", "github-copilot", "github-copilot-cli":
            return "copilot"
        case "droid", "factory", "factory-droid":
            return "droid"
        case "kiro", "kiro-cli":
            return "kiro"
        case "qwen", "qwen-code", "qwencode":
            return "qwen"
        case "kimi", "kimi-cli", "kimicli":
            return "kimi"
        case "pi", "omp", "oh-my-pi", "oh my pi":
            return "pi"
        case "hermes", "hermes-agent", "hermes-agents":
            return "hermes"
        case AdeckHUDManager.agentTaskSource, "adeck-daemon":
            return AdeckHUDManager.agentTaskSource
        default:
            return source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    private var canonicalSource: String {
        Self.canonicalSource(for: source)
    }

    private var statusBadgeColor: Color? {
        if let status {
            switch status {
            case .idle:
                return nil
            case .running, .processing:
                return Color(red: 0.30, green: 0.82, blue: 0.48)
            case .waitingApproval:
                return Color(red: 0.96, green: 0.64, blue: 0.22)
            case .waitingQuestion:
                return Color(red: 0.38, green: 0.72, blue: 1.0)
            case .errored:
                return Color(red: 0.95, green: 0.34, blue: 0.32)
            }
        }
        return isRunning ? Color(red: 0.30, green: 0.82, blue: 0.48) : nil
    }

    public var body: some View {
        ZStack(alignment: .bottomTrailing) {
            glyph
                .frame(width: size, height: size)

            if let badgeColor = statusBadgeColor {
                let dotSize = max(5.0, min(6.5, size * 0.33))
                Circle()
                    .fill(badgeColor)
                    .frame(width: dotSize, height: dotSize)
                    .overlay(
                        Circle()
                            .stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.2)
                    )
                    .offset(x: 1.5, y: 1.5)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var glyph: some View {
        switch canonicalSource {
        case "claude":
            if let image = cliIcon(source: "claude", size: size) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                ClaudeStarburstShape()
                    .fill(Color(red: 0.85, green: 0.47, blue: 0.34))
            }

        case "codex":
            OpenAIBlossomShape()
                .stroke(
                    Color.primary.opacity(0.92),
                    style: StrokeStyle(
                        lineWidth: max(1.05, size * 0.075),
                        lineCap: .round,
                        lineJoin: .round
                    )
                )

        case "cursor":
            CursorBrandShape()
                .fill(Color.primary.opacity(0.92), style: FillStyle(eoFill: true))

        case "gemini":
            GeminiSparkleShape()
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.26, green: 0.52, blue: 0.96),
                            Color(red: 0.61, green: 0.45, blue: 0.80),
                            Color(red: 0.85, green: 0.40, blue: 0.44),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

        case "trae":
            TraeBrandGlyph()

        case "opencode":
            OpenCodeBrandGlyph()

        case "antigravity":
            if let image = cliIcon(source: "antigravity", size: size) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Image(systemName: "sparkles")
                    .font(.system(size: size * 0.72, weight: .medium))
                    .foregroundStyle(fallbackColor ?? .secondary)
            }

        case "windsurf":
            AgentMonogramGlyph(symbol: "wind", tint: Color(red: 0.04, green: 0.71, blue: 0.64), size: size)

        case "amp":
            AgentMonogramGlyph(symbol: "bolt.fill", tint: Color(red: 0.95, green: 0.31, blue: 0.25), size: size)

        case "auggie":
            AgentMonogramGlyph(symbol: "diamond.inset.filled", tint: Color(red: 0.22, green: 0.74, blue: 0.97), size: size)

        case "goose":
            AgentMonogramGlyph(symbol: "bird.fill", tint: Color(red: 0.18, green: 0.83, blue: 0.75), size: size)

        case "crush":
            AgentMonogramGlyph(symbol: "flame.fill", tint: Color(red: 0.93, green: 0.28, blue: 0.60), size: size)

        case "aider":
            AgentMonogramGlyph(symbol: "arrow.triangle.branch", tint: Color(red: 0.13, green: 0.77, blue: 0.37), size: size)

        case "copilot":
            AgentMonogramGlyph(symbol: "airplane", tint: Color(red: 0.49, green: 0.53, blue: 0.97), size: size)

        case "droid":
            AgentMonogramGlyph(symbol: "cpu.fill", tint: Color(red: 0.98, green: 0.45, blue: 0.09), size: size)

        case "kiro":
            AgentMonogramGlyph(symbol: "hexagon.fill", tint: Color(red: 0.55, green: 0.43, blue: 0.94), size: size)

        case "qwen":
            AgentMonogramGlyph(symbol: "sparkles.rectangle.stack.fill", tint: Color(red: 0.38, green: 0.36, blue: 0.93), size: size)

        case "kimi":
            AgentMonogramGlyph(symbol: "moon.stars.fill", tint: Color(red: 0.27, green: 0.72, blue: 0.90), size: size)

        case "pi":
            AgentMonogramGlyph(symbol: "function", tint: Color(red: 0.90, green: 0.62, blue: 0.27), size: size)

        case "hermes":
            AgentMonogramGlyph(symbol: "paperplane.fill", tint: Color(red: 0.75, green: 0.52, blue: 0.99), size: size)

        case AdeckHUDManager.agentTaskSource:
            AdeckDaemonIcon(size: size, style: .branded)

        default:
            if let image = cliIcon(source: canonicalSource, size: size) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
            } else {
                Image(systemName: "sparkles")
                    .font(.system(size: size * 0.72, weight: .medium))
                    .foregroundStyle(fallbackColor ?? .secondary)
            }
        }
    }
}

// MARK: - Vector Brand Shapes

/// 6-lobe interlocking OpenAI blossom used for Codex. Each strand starts at an
/// inner regular-hexagon vertex, runs tangent to its outer lobe circle, wraps
/// around the lobe, and terminates where it meets the adjacent lobe.
private struct OpenAIBlossomShape: Shape {
    func path(in rect: CGRect) -> Path {
        let cx = rect.midX
        let cy = rect.midY
        let scale = min(rect.width, rect.height) / 24.0
        let path = CGMutablePath()

        let lobeDistance: CGFloat = 6.35
        let innerHexRadius: CGFloat = 2.60
        let apothem: CGFloat = innerHexRadius * sqrt(3.0) / 2.0
        let c0x: CGFloat = lobeDistance * 0.5
        let c0y: CGFloat = lobeDistance * sqrt(3.0) / 2.0
        let lobeRadius: CGFloat = c0y - apothem

        let dx = -lobeDistance * 0.5
        let dy = sqrt(max(0, lobeRadius * lobeRadius - (lobeDistance * 0.5) * (lobeDistance * 0.5)))
        let outerMeetAngle = atan2(dy, dx)
        let startAngle: CGFloat = -.pi / 2.0

        for index in 0..<6 {
            let rotation = CGFloat(index) * (.pi / 3.0) + (.pi / 6.0)
            let transform = CGAffineTransform(translationX: cx, y: cy)
                .scaledBy(x: scale, y: -scale)
                .rotated(by: rotation)

            let strand = CGMutablePath()
            strand.move(to: CGPoint(x: -innerHexRadius * 0.5, y: apothem))
            strand.addLine(to: CGPoint(x: c0x, y: apothem))
            strand.addArc(
                center: CGPoint(x: c0x, y: c0y),
                radius: lobeRadius,
                startAngle: startAngle,
                endAngle: outerMeetAngle,
                clockwise: false
            )
            path.addPath(strand, transform: transform)
        }

        return Path(path)
    }
}

/// Vector fallback for the Claude starburst if bundle PNG resources are absent.
private struct ClaudeStarburstShape: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) * 0.48
        let innerRadius = radius * 0.30
        let rayCount = 12
        let path = CGMutablePath()

        for index in 0..<rayCount {
            let angle = CGFloat(index) * (2.0 * .pi / CGFloat(rayCount)) - (.pi / 2.0)
            let rayLength = index.isMultiple(of: 2) ? radius : radius * 0.88
            let halfAngle = CGFloat(0.11)
            let p1 = CGPoint(
                x: center.x + innerRadius * cos(angle - halfAngle),
                y: center.y + innerRadius * sin(angle - halfAngle)
            )
            let tip = CGPoint(
                x: center.x + rayLength * cos(angle),
                y: center.y + rayLength * sin(angle)
            )
            let p2 = CGPoint(
                x: center.x + innerRadius * cos(angle + halfAngle),
                y: center.y + innerRadius * sin(angle + halfAngle)
            )
            if index == 0 {
                path.move(to: p1)
            } else {
                path.addLine(to: p1)
            }
            path.addLine(to: tip)
            path.addLine(to: p2)
        }
        path.closeSubpath()
        return Path(path)
    }
}

/// 4-point concave sparkle mark used for Gemini.
private struct GeminiSparkleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let cx = rect.midX
        let cy = rect.midY
        let r = min(rect.width, rect.height) * 0.48
        var path = Path()
        path.move(to: CGPoint(x: cx, y: cy - r))
        path.addQuadCurve(
            to: CGPoint(x: cx + r, y: cy),
            control: CGPoint(x: cx, y: cy)
        )
        path.addQuadCurve(
            to: CGPoint(x: cx, y: cy + r),
            control: CGPoint(x: cx, y: cy)
        )
        path.addQuadCurve(
            to: CGPoint(x: cx - r, y: cy),
            control: CGPoint(x: cx, y: cy)
        )
        path.addQuadCurve(
            to: CGPoint(x: cx, y: cy - r),
            control: CGPoint(x: cx, y: cy)
        )
        path.closeSubpath()
        return path
    }
}

/// Shared vector geometry matching the official Cursor logo: a subtly rounded
/// point-up regular hexagon with an inset negative-space cursor-arrow cutout.
enum CursorBrandGeometry {
    static func outerHexagonPath(center: CGPoint, radius r: CGFloat) -> CGPath {
        let dx = r * sqrt(3.0) / 2.0
        let dy = r * 0.5
        let vertices = [
            CGPoint(x: center.x, y: center.y - r),
            CGPoint(x: center.x + dx, y: center.y - dy),
            CGPoint(x: center.x + dx, y: center.y + dy),
            CGPoint(x: center.x, y: center.y + r),
            CGPoint(x: center.x - dx, y: center.y + dy),
            CGPoint(x: center.x - dx, y: center.y - dy),
        ]
        let path = CGMutablePath()
        addRoundedPolygon(vertices, cornerRadius: r * 0.095, to: path)
        return path
    }

    static func cutoutArrowPath(center: CGPoint, radius r: CGFloat) -> CGPath {
        let dx = r * sqrt(3.0) / 2.0
        let dy = r * 0.5
        // Inset proportions matched to Cursor's official mark (`cli-icons/cursor.png`):
        // top bar sits just inside the upper vertices and the bottom tip stops just above
        // the bottom vertex so all three corner bridges stay crisp at small sizes.
        let dxi = dx * 0.895
        let dyi = dy * 0.895
        let riBottom = r * 0.91
        let vertices = [
            CGPoint(x: center.x - dxi, y: center.y - dyi),
            CGPoint(x: center.x + dxi, y: center.y - dyi),
            CGPoint(x: center.x, y: center.y + riBottom),
            CGPoint(x: center.x, y: center.y),
        ]
        let path = CGMutablePath()
        addRoundedPolygon(vertices, cornerRadius: r * 0.008, to: path)
        return path
    }

    private static func addRoundedPolygon(
        _ vertices: [CGPoint],
        cornerRadius: CGFloat,
        to path: CGMutablePath
    ) {
        guard vertices.count >= 3 else { return }
        let last = vertices[vertices.count - 1]
        let first = vertices[0]
        let start = CGPoint(x: (last.x + first.x) / 2, y: (last.y + first.y) / 2)
        path.move(to: start)
        for index in vertices.indices {
            let current = vertices[index]
            let next = vertices[(index + 1) % vertices.count]
            if cornerRadius > 0 {
                path.addArc(tangent1End: current, tangent2End: next, radius: cornerRadius)
            } else {
                path.addLine(to: current)
            }
        }
        path.closeSubpath()
    }
}

/// Official Cursor hexagon + cursor-arrow cutout mark rendered with even-odd fill.
private struct CursorBrandShape: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) * 0.47
        let combined = CGMutablePath()
        combined.addPath(CursorBrandGeometry.outerHexagonPath(center: center, radius: radius))
        combined.addPath(CursorBrandGeometry.cutoutArrowPath(center: center, radius: radius))
        return Path(combined)
    }
}

/// Neon-green bracketed twin-diamond glyph used for Trae / TraeCli.
private struct TraeBrandGlyph: View {
    private let brandGreen = Color(red: 0.20, green: 0.90, blue: 0.52)

    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height)
            let ox = (size.width - s) / 2
            let oy = (size.height - s) / 2
            let stroke = max(1.4, s * 0.14)

            let frame = CGRect(
                x: ox + s * 0.12,
                y: oy + s * 0.20,
                width: s * 0.76,
                height: s * 0.60
            )
            context.stroke(
                Path(roundedRect: frame, cornerRadius: s * 0.10),
                with: .color(brandGreen),
                lineWidth: stroke
            )

            let diamondR = s * 0.095
            for xFactor in [0.39, 0.61] {
                let dcx = ox + s * xFactor
                let dcy = oy + s * 0.50
                var diamond = Path()
                diamond.move(to: CGPoint(x: dcx, y: dcy - diamondR))
                diamond.addLine(to: CGPoint(x: dcx + diamondR, y: dcy))
                diamond.addLine(to: CGPoint(x: dcx, y: dcy + diamondR))
                diamond.addLine(to: CGPoint(x: dcx - diamondR, y: dcy))
                diamond.closeSubpath()
                context.fill(diamond, with: .color(brandGreen))
            }
        }
    }
}

/// Geometric nested-frame glyph used for OpenCode.
private struct OpenCodeBrandGlyph: View {
    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height)
            let ox = (size.width - s) / 2
            let oy = (size.height - s) / 2
            let outer = CGRect(x: ox + s * 0.18, y: oy + s * 0.10, width: s * 0.64, height: s * 0.80)
            let inner = CGRect(x: ox + s * 0.34, y: oy + s * 0.26, width: s * 0.32, height: s * 0.48)
            let innerLower = CGRect(x: ox + s * 0.34, y: oy + s * 0.44, width: s * 0.32, height: s * 0.30)

            var frame = Path()
            frame.addRect(outer)
            frame.addRect(inner)
            context.fill(frame, with: .color(.primary.opacity(0.92)), style: FillStyle(eoFill: true))
            context.fill(Path(innerLower), with: .color(.primary.opacity(0.38)))
        }
    }
}

/// Crisp tinted vector badge for Tier 1 agents that do not ship bundled raster logos.
private struct AgentMonogramGlyph: View {
    let symbol: String
    let tint: Color
    let size: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(tint.opacity(0.18))
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .strokeBorder(tint.opacity(0.55), lineWidth: max(0.8, size * 0.055))
            Image(systemName: symbol)
                .font(.system(size: size * 0.52, weight: .semibold))
                .foregroundStyle(tint)
        }
    }
}
