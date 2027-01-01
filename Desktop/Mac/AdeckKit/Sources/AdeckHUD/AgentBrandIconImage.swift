#if os(macOS)
import AdeckCore
import AppKit
import Foundation

/// Cached, Retina-sharp AppKit `NSImage` renderer for AI Coding Agent brand icons
/// and the wireframe Terminal icon used in the left sidebar (`VerticalTabRailAppKitView`).
///
/// Mirrors `AgentBrandIcon` (SwiftUI) geometry and brand palette pixel-for-pixel
/// while staying pure AppKit with O(1) cache lookups on scroll and tab selection.
@MainActor
public enum AgentBrandIconImage {
    private static var cache: [String: NSImage] = [:]
    private static let maxCacheEntries = 256

    /// Returns a cached, appearance-calibrated `NSImage` for the given Agent source
    /// at the requested point size.
    public static func nsImage(
        for source: String,
        pointSize: CGFloat = 14,
        isDark: Bool
    ) -> NSImage {
        let canonical = AgentBrandIcon.canonicalSource(for: source)
        let sizeBucket = Int((pointSize * 10).rounded())
        let cacheKey = "\(canonical)|\(sizeBucket)|\(isDark ? "d" : "l")"
        if let cached = cache[cacheKey] {
            return cached
        }

        let rendered = renderImage(canonicalSource: canonical, pointSize: pointSize, isDark: isDark)
        if cache.count >= maxCacheEntries {
            cache.removeAll(keepingCapacity: true)
        }
        cache[cacheKey] = rendered
        return rendered
    }

    /// Returns a cached wireframe Terminal SF Symbol (`terminal`) configured at
    /// the given point size and weight. Caller tints via `NSImageView.contentTintColor`
    /// or tinted image copy when embedded in `NSTextAttachment`.
    public static func terminalWireframeImage(
        pointSize: CGFloat = 12,
        weight: NSFont.Weight = .regular,
        tintColor: NSColor? = nil
    ) -> NSImage {
        let base = NSImage(
            systemSymbolName: "terminal",
            accessibilityDescription: String(localized: "Terminal")
        ) ?? NSImage(size: NSSize(width: pointSize, height: pointSize))
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        let configured = base.withSymbolConfiguration(config) ?? base
        guard let tintColor else {
            return configured
        }
        return tintedSymbolImage(configured, color: tintColor)
    }

    /// Clears the icon cache (useful for tests or memory pressure hooks).
    public static func clearCache() {
        cache.removeAll()
    }

    // MARK: - Private Rendering

    private static func renderImage(
        canonicalSource: String,
        pointSize: CGFloat,
        isDark: Bool
    ) -> NSImage {
        let size = NSSize(width: pointSize, height: pointSize)
        let primaryInk: NSColor = isDark
            ? NSColor(white: 1.0, alpha: 0.92)
            : NSColor(white: 0.08, alpha: 0.88)

        switch canonicalSource {
        case "claude":
            if let raster = cliIcon(source: "claude", size: pointSize) {
                return resizedRaster(raster, to: size)
            }
            return drawVector(size: size) { rect in
                drawClaudeStarburst(in: rect)
            }

        case "antigravity":
            if let raster = cliIcon(source: "antigravity", size: pointSize) {
                return resizedRaster(raster, to: size)
            }
            return fallbackSparkles(pointSize: pointSize, isDark: isDark)

        case "codex":
            return drawVector(size: size) { rect in
                drawOpenAIBlossom(in: rect, strokeColor: primaryInk)
            }

        case "cursor":
            return drawVector(size: size) { rect in
                drawCursorMark(in: rect, fillColor: primaryInk)
            }

        case "gemini":
            return drawVector(size: size) { rect in
                drawGeminiSparkle(in: rect)
            }

        case "trae":
            // Calibrated green for WCAG contrast in Light Mode while preserving neon emerald in Dark Mode.
            let brandGreen = isDark
                ? NSColor(srgbRed: 0.20, green: 0.90, blue: 0.52, alpha: 1.0)
                : NSColor(srgbRed: 0.07, green: 0.62, blue: 0.33, alpha: 1.0)
            return drawVector(size: size) { rect in
                drawTraeMark(in: rect, color: brandGreen)
            }

        case "opencode":
            let secondaryInk: NSColor = isDark
                ? NSColor(white: 1.0, alpha: 0.38)
                : NSColor(white: 0.08, alpha: 0.32)
            return drawVector(size: size) { rect in
                drawOpenCodeMark(in: rect, primary: primaryInk, secondary: secondaryInk)
            }

        case "windsurf":
            return drawMonogram(symbol: "wind", tint: NSColor(srgbRed: 0.04, green: 0.71, blue: 0.64, alpha: 1), size: size, isDark: isDark)
        case "amp":
            return drawMonogram(symbol: "bolt.fill", tint: NSColor(srgbRed: 0.95, green: 0.31, blue: 0.25, alpha: 1), size: size, isDark: isDark)
        case "auggie":
            return drawMonogram(symbol: "diamond.inset.filled", tint: NSColor(srgbRed: 0.22, green: 0.74, blue: 0.97, alpha: 1), size: size, isDark: isDark)
        case "goose":
            return drawMonogram(symbol: "bird.fill", tint: NSColor(srgbRed: 0.18, green: 0.83, blue: 0.75, alpha: 1), size: size, isDark: isDark)
        case "crush":
            return drawMonogram(symbol: "flame.fill", tint: NSColor(srgbRed: 0.93, green: 0.28, blue: 0.60, alpha: 1), size: size, isDark: isDark)
        case "aider":
            return drawMonogram(symbol: "arrow.triangle.branch", tint: NSColor(srgbRed: 0.13, green: 0.77, blue: 0.37, alpha: 1), size: size, isDark: isDark)
        case "copilot":
            return drawMonogram(symbol: "airplane", tint: NSColor(srgbRed: 0.49, green: 0.53, blue: 0.97, alpha: 1), size: size, isDark: isDark)
        case "droid":
            return drawMonogram(symbol: "cpu.fill", tint: NSColor(srgbRed: 0.98, green: 0.45, blue: 0.09, alpha: 1), size: size, isDark: isDark)
        case "kiro":
            return drawMonogram(symbol: "hexagon.fill", tint: NSColor(srgbRed: 0.55, green: 0.43, blue: 0.94, alpha: 1), size: size, isDark: isDark)
        case "qwen":
            return drawMonogram(symbol: "sparkles.rectangle.stack.fill", tint: NSColor(srgbRed: 0.38, green: 0.36, blue: 0.93, alpha: 1), size: size, isDark: isDark)
        case "kimi":
            return drawMonogram(symbol: "moon.stars.fill", tint: NSColor(srgbRed: 0.27, green: 0.72, blue: 0.90, alpha: 1), size: size, isDark: isDark)
        case "pi":
            return drawMonogram(symbol: "function", tint: NSColor(srgbRed: 0.90, green: 0.62, blue: 0.27, alpha: 1), size: size, isDark: isDark)
        case "hermes":
            return drawMonogram(symbol: "paperplane.fill", tint: NSColor(srgbRed: 0.75, green: 0.52, blue: 0.99, alpha: 1), size: size, isDark: isDark)
        case AdeckHUDManager.agentTaskSource:
            return drawMonogram(symbol: "cpu.fill", tint: isDark ? AdeckHighlight.nsAccent : AdeckHighlight.nsForeground, size: size, isDark: isDark)

        default:
            if let raster = cliIcon(source: canonicalSource, size: pointSize) {
                return resizedRaster(raster, to: size)
            }
            return fallbackSparkles(pointSize: pointSize, isDark: isDark)
        }
    }

    private static func drawVector(
        size: NSSize,
        handler: @escaping (CGRect) -> Void
    ) -> NSImage {
        let image = NSImage(size: size, flipped: true) { rect in
            handler(rect)
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func resizedRaster(_ source: NSImage, to size: NSSize) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            NSGraphicsContext.current?.imageInterpolation = .high
            source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func fallbackSparkles(pointSize: CGFloat, isDark: Bool) -> NSImage {
        let symbol = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            ?? NSImage(size: NSSize(width: pointSize, height: pointSize))
        let configured = symbol.withSymbolConfiguration(.init(pointSize: pointSize * 0.76, weight: .medium)) ?? symbol
        let tint = isDark ? AdeckHighlight.nsForeground : AdeckHighlight.nsAccent
        return tintedSymbolImage(configured, color: tint)
    }

    private static func tintedSymbolImage(_ symbol: NSImage, color: NSColor) -> NSImage {
        let size = symbol.size
        guard size.width > 0, size.height > 0 else { return symbol }
        let image = NSImage(size: size, flipped: false) { rect in
            symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func drawOpenAIBlossom(in rect: CGRect, strokeColor: NSColor) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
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
        let dy = sqrt(max(0, lobeRadius * lobeRadius - dx * dx))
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

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setStrokeColor(strokeColor.cgColor)
        ctx.setLineWidth(max(1.05, min(rect.width, rect.height) * 0.08))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawClaudeStarburst(in rect: CGRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) * 0.48
        let innerRadius = radius * 0.30
        let rayCount = 12
        let path = CGMutablePath()

        for index in 0..<rayCount {
            let angle = CGFloat(index) * (2.0 * .pi / CGFloat(rayCount)) - (.pi / 2.0)
            let rayLength = index.isMultiple(of: 2) ? radius : radius * 0.88
            let halfAngle: CGFloat = 0.11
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

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1.0).cgColor)
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func drawCursorMark(in rect: CGRect, fillColor: NSColor) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) * 0.47
        let combined = CGMutablePath()
        combined.addPath(CursorBrandGeometry.outerHexagonPath(center: center, radius: radius))
        combined.addPath(CursorBrandGeometry.cutoutArrowPath(center: center, radius: radius))

        ctx.saveGState()
        ctx.addPath(combined)
        ctx.setFillColor(fillColor.cgColor)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()
    }

    private static func drawGeminiSparkle(in rect: CGRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let cx = rect.midX
        let cy = rect.midY
        let r = min(rect.width, rect.height) * 0.48
        let path = CGMutablePath()
        path.move(to: CGPoint(x: cx, y: cy - r))
        path.addQuadCurve(to: CGPoint(x: cx + r, y: cy), control: CGPoint(x: cx, y: cy))
        path.addQuadCurve(to: CGPoint(x: cx, y: cy + r), control: CGPoint(x: cx, y: cy))
        path.addQuadCurve(to: CGPoint(x: cx - r, y: cy), control: CGPoint(x: cx, y: cy))
        path.addQuadCurve(to: CGPoint(x: cx, y: cy - r), control: CGPoint(x: cx, y: cy))
        path.closeSubpath()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        let colors = [
            NSColor(srgbRed: 0.26, green: 0.52, blue: 0.96, alpha: 1.0).cgColor,
            NSColor(srgbRed: 0.61, green: 0.45, blue: 0.80, alpha: 1.0).cgColor,
            NSColor(srgbRed: 0.85, green: 0.40, blue: 0.44, alpha: 1.0).cgColor,
        ] as CFArray
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0.0, 0.52, 1.0]
        ) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.minX, y: rect.minY),
                end: CGPoint(x: rect.maxX, y: rect.maxY),
                options: []
            )
        }
        ctx.restoreGState()
    }

    private static func drawTraeMark(in rect: CGRect, color: NSColor) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let s = min(rect.width, rect.height)
        let ox = rect.minX + (rect.width - s) * 0.5
        let oy = rect.minY + (rect.height - s) * 0.5
        let stroke = max(1.3, s * 0.13)

        let frame = CGRect(x: ox + s * 0.12, y: oy + s * 0.20, width: s * 0.76, height: s * 0.60)
        let framePath = CGPath(roundedRect: frame, cornerWidth: s * 0.10, cornerHeight: s * 0.10, transform: nil)

        ctx.saveGState()
        ctx.addPath(framePath)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(stroke)
        ctx.strokePath()

        let diamondR = s * 0.095
        ctx.setFillColor(color.cgColor)
        for xFactor in [0.39, 0.61] {
            let dcx = ox + s * xFactor
            let dcy = oy + s * 0.50
            let diamond = CGMutablePath()
            diamond.move(to: CGPoint(x: dcx, y: dcy - diamondR))
            diamond.addLine(to: CGPoint(x: dcx + diamondR, y: dcy))
            diamond.addLine(to: CGPoint(x: dcx, y: dcy + diamondR))
            diamond.addLine(to: CGPoint(x: dcx - diamondR, y: dcy))
            diamond.closeSubpath()
            ctx.addPath(diamond)
            ctx.fillPath()
        }
        ctx.restoreGState()
    }

    private static func drawOpenCodeMark(in rect: CGRect, primary: NSColor, secondary: NSColor) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let s = min(rect.width, rect.height)
        let ox = rect.minX + (rect.width - s) * 0.5
        let oy = rect.minY + (rect.height - s) * 0.5
        let outer = CGRect(x: ox + s * 0.18, y: oy + s * 0.10, width: s * 0.64, height: s * 0.80)
        let inner = CGRect(x: ox + s * 0.34, y: oy + s * 0.26, width: s * 0.32, height: s * 0.48)
        let innerLower = CGRect(x: ox + s * 0.34, y: oy + s * 0.44, width: s * 0.32, height: s * 0.30)

        let frame = CGMutablePath()
        frame.addRect(outer)
        frame.addRect(inner)

        ctx.saveGState()
        ctx.addPath(frame)
        ctx.setFillColor(primary.cgColor)
        ctx.fillPath(using: .evenOdd)

        ctx.setFillColor(secondary.cgColor)
        ctx.fill(innerLower)
        ctx.restoreGState()
    }

    private static func drawMonogram(
        symbol: String,
        tint: NSColor,
        size: NSSize,
        isDark: Bool
    ) -> NSImage {
        let adjustedTint = isDark ? tint : (tint.blended(withFraction: 0.22, of: .black) ?? tint)
        return drawVector(size: size) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }
            let s = min(rect.width, rect.height)
            let insetRect = rect.insetBy(dx: 0.5, dy: 0.5)
            let radius = s * 0.26
            let rounded = CGPath(roundedRect: insetRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

            ctx.saveGState()
            ctx.addPath(rounded)
            ctx.setFillColor(adjustedTint.withAlphaComponent(isDark ? 0.18 : 0.14).cgColor)
            ctx.fillPath()

            ctx.addPath(rounded)
            ctx.setStrokeColor(adjustedTint.withAlphaComponent(0.55).cgColor)
            ctx.setLineWidth(max(0.8, s * 0.055))
            ctx.strokePath()
            ctx.restoreGState()

            if let sym = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: s * 0.50, weight: .semibold)) {
                let tinted = tintedSymbolImage(sym, color: adjustedTint)
                let symSize = tinted.size
                let drawRect = CGRect(
                    x: rect.midX - symSize.width * 0.5,
                    y: rect.midY - symSize.height * 0.5,
                    width: symSize.width,
                    height: symSize.height
                )
                tinted.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }
        }
    }
}
#endif
