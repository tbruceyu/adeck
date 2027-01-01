import AppKit
import SwiftUI

/// Rendering mode for the simplified Adeck robot glyph used to represent AdeckDaemon.
public enum AdeckDaemonIconStyle: Sendable {
    /// Adapts to the surrounding foreground style (titlebar buttons, sidebar tiles, menus).
    case monochrome
    /// Full-color simplified version of the Adeck app icon (headers, empty states, badges).
    case branded
}

/// Simplified vector adaptation of the Adeck robot app icon used globally for AdeckDaemon.
///
/// Pure SwiftUI `Canvas` geometry with zero bitmap allocations so it stays crisp from
/// 11pt menu/titlebar badges up to 48pt empty-state illustrations.
public struct AdeckDaemonIcon: View {
    public var size: CGFloat
    public var style: AdeckDaemonIconStyle

    public init(size: CGFloat = 16, style: AdeckDaemonIconStyle = .monochrome) {
        self.size = size
        self.style = style
    }

    public var body: some View {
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
                // Fill antenna, side ear-pods, and head frame with an even-odd visor cutout.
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

                // Terminal prompt glyph inside the negative-space visor.
                let promptStroke = StrokeStyle(
                    lineWidth: max(1.1, 1.55 * s),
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

                // Antenna stem & glowing tip.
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

                // Side ear-pods.
                context.fill(
                    leftEar,
                    with: .linearGradient(earGradient, startPoint: pt(2.5, 11.4), endPoint: pt(2.5, 16.9))
                )
                context.fill(
                    rightEar,
                    with: .linearGradient(earGradient, startPoint: pt(21.5, 11.4), endPoint: pt(21.5, 16.9))
                )

                // Main rounded robot head shell.
                context.fill(
                    headOuter,
                    with: .linearGradient(shellGradient, startPoint: pt(12, 6.7), endPoint: pt(12, 21.0))
                )
                context.stroke(
                    headOuter,
                    with: .color(Color.white.opacity(0.32)),
                    lineWidth: max(0.5, 0.55 * s)
                )

                // Dark rounded visor screen.
                context.fill(
                    visorPath,
                    with: .linearGradient(visorGradient, startPoint: pt(12, 9.4), endPoint: pt(12, 18.3))
                )

                // Subtle top screen reflection.
                let sheenRect = rect(7.0, 10.0, 10.0, 2.0)
                let sheenPath = Path(roundedRect: sheenRect, cornerRadius: 1.0 * s, style: .continuous)
                context.fill(sheenPath, with: .color(Color.white.opacity(0.08)))

                // Crisp green terminal face (> _ and $ at larger sizes).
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
            // Compact: crisp '>_' optimized for 11–22pt icons.
            path.move(to: pt(8.3, 11.9))
            path.addLine(to: pt(10.8, 13.85))
            path.addLine(to: pt(8.3, 15.8))

            path.move(to: pt(12.2, 15.8))
            path.addLine(to: pt(15.6, 15.8))
        }
        return path
    }

    /// Renders a monochrome template `NSImage` for AppKit menus and context menus.
    public static func makeTemplateNSImage(size: CGFloat = 14) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let s = min(rect.width, rect.height) / 24.0
            let ox = (rect.width - 24.0 * s) / 2.0
            let oy = (rect.height - 24.0 * s) / 2.0

            func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
                NSPoint(x: ox + x * s, y: oy + y * s)
            }
            func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
                NSRect(x: ox + x * s, y: oy + y * s, width: w * s, height: h * s)
            }

            NSColor.black.setFill()
            NSColor.black.setStroke()

            NSBezierPath(ovalIn: box(10.35, 1.35, 3.3, 3.3)).fill()

            let stem = NSBezierPath()
            stem.move(to: pt(12.0, 4.35))
            stem.line(to: pt(12.0, 7.0))
            stem.lineWidth = max(1.15, 1.55 * s)
            stem.lineCapStyle = .round
            stem.stroke()

            NSBezierPath(roundedRect: box(1.3, 11.4, 2.5, 5.5), xRadius: 1.25 * s, yRadius: 1.25 * s).fill()
            NSBezierPath(roundedRect: box(20.2, 11.4, 2.5, 5.5), xRadius: 1.25 * s, yRadius: 1.25 * s).fill()

            let headFrame = NSBezierPath(
                roundedRect: box(3.4, 6.7, 17.2, 14.3),
                xRadius: 5.5 * s,
                yRadius: 5.5 * s
            )
            let visor = NSBezierPath(
                roundedRect: box(6.0, 9.4, 12.0, 8.9),
                xRadius: 2.8 * s,
                yRadius: 2.8 * s
            )
            headFrame.append(visor)
            headFrame.windingRule = .evenOdd
            headFrame.fill()

            let prompt = NSBezierPath()
            prompt.move(to: pt(8.3, 11.9))
            prompt.line(to: pt(10.8, 13.85))
            prompt.line(to: pt(8.3, 15.8))
            prompt.move(to: pt(12.2, 15.8))
            prompt.line(to: pt(15.6, 15.8))
            prompt.lineWidth = max(1.1, 1.55 * s)
            prompt.lineCapStyle = .round
            prompt.lineJoinStyle = .round
            prompt.stroke()

            return true
        }
        image.isTemplate = true
        return image
    }
}
