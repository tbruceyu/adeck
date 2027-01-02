#if os(macOS)
import AdeckHUD
import AppKit
import QuartzCore
import SwiftUI

/// Reusable pure-AppKit leading icon & status composite view for left-sidebar
/// tab rows and compact tiles.
///
/// Separates identity, surface mode (Terminal vs. Visual Agent), and live status
/// with zero overlap across three dedicated anchors:
/// - **Center icon**: Cached AI Coding Agent brand icon (`AgentBrandIconImage`) or
///   wireframe Terminal SF Symbol (`terminal`).
/// - **Bottom-right (`>_` micro-stamp)**: Shown on Terminal-mode Agents
///   (`agentSource != nil && !isVisualAgent`) so users can distinguish CLI Agents
///   running in native terminals from Visual Agent sessions (clean brand icon) and
///   plain shells (wireframe terminal icon).
/// - **Directly below icon (3-dot whisper wave)**: Calm GPU-composited opacity wave
///   for `.working` tabs (no spinning halo, honors Reduce Motion).
/// - **Bottom-left corner badge** (expanded rows): Static red dot (`.attention`),
///   green dot (`.completed`), yellow/amber dot (`.bell`), custom tab-color dot,
///   or indigo moon / muted clock for reclaimed tabs.
@MainActor
final class TabRailIdentityBadgeView: NSView {
    enum Style {
        /// Expanded sidebar row (`18x22` layout frame inside a `25pt` row; `14x14` resting icon).
        case expandedRow
        /// Compact collapsed rail tile (`26x26` / `22x22` layout frame inside a `32pt` / `28pt` tile;
        /// delegates static corner dots to the outer tile's corner status dot).
        case compactTile(isSubGroup: Bool)
    }

    private let iconImageView = NSImageView(frame: .zero)

    // Bottom-right `>_` micro-stamp for Terminal-mode Agents.
    private let terminalStampLayer = CALayer()
    private let terminalStampGlyphLayer = CAShapeLayer()

    // Calm 3-dot whisper wave positioned directly below the icon when `.working`.
    private let whisperDotsContainerLayer = CALayer()
    private let whisperDotLayers: [CALayer] = (0..<3).map { _ in CALayer() }

    // Bottom-left static status dot / reclaimed micro-symbol (expanded rows).
    private let cornerDotLayer = CALayer()
    private let cornerBadgeBackdrop = NSView(frame: .zero)
    private let cornerBadgeSymbol = NSImageView(frame: .zero)

    private var style: Style
    private(set) var agentSource: String?
    private(set) var isVisualAgent = false
    private(set) var visualStatus: TabRailVisualStatus = .idle
    private var isSelectedVisual = false
    private var tabColor: TerminalTabColor = .none
    private var compactSelectedTint: NSColor?
    private var isWhisperAnimating = false

    private static let whisperAnimationKey = "adeck.tabRail.whisperDotPulse"
    private static let whisperDuration: CFTimeInterval = 1.65
    private static let whisperStagger: CFTimeInterval = 0.26

    // MARK: - Testing Accessors

    var isShowingWorkingDotsForTesting: Bool {
        !whisperDotsContainerLayer.isHidden
    }

    var isShowingTerminalStampForTesting: Bool {
        !terminalStampLayer.isHidden
    }

    var isShowingCornerDotForTesting: Bool {
        !cornerDotLayer.isHidden
    }

    var isShowingCornerSymbolForTesting: Bool {
        !cornerBadgeBackdrop.isHidden
    }

    var iconFrameForTesting: CGRect {
        iconImageView.frame
    }

    var terminalStampFrameForTesting: CGRect {
        terminalStampLayer.frame
    }

    var cornerDotFrameForTesting: CGRect {
        cornerDotLayer.frame
    }

    var cornerDotBackgroundColorForTesting: CGColor? {
        cornerDotLayer.backgroundColor
    }

    var workingDotsFrameForTesting: CGRect {
        whisperDotsContainerLayer.frame
    }

    var displayedImageForTesting: NSImage? {
        iconImageView.image
    }

    // MARK: - Lifecycle

    init(style: Style = .expandedRow) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false

        iconImageView.imageScaling = .scaleProportionallyDown
        addSubview(iconImageView)

        terminalStampLayer.isHidden = true
        terminalStampLayer.cornerCurve = .continuous
        terminalStampGlyphLayer.fillColor = NSColor.clear.cgColor
        terminalStampGlyphLayer.lineCap = .round
        terminalStampGlyphLayer.lineJoin = .round
        terminalStampLayer.addSublayer(terminalStampGlyphLayer)
        layer?.addSublayer(terminalStampLayer)

        whisperDotsContainerLayer.isHidden = true
        for dot in whisperDotLayers {
            whisperDotsContainerLayer.addSublayer(dot)
        }
        layer?.addSublayer(whisperDotsContainerLayer)

        cornerDotLayer.isHidden = true
        layer?.addSublayer(cornerDotLayer)

        cornerBadgeBackdrop.wantsLayer = true
        cornerBadgeBackdrop.isHidden = true
        addSubview(cornerBadgeBackdrop)

        cornerBadgeSymbol.imageScaling = .scaleProportionallyDown
        cornerBadgeBackdrop.addSubview(cornerBadgeSymbol)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopWhisperAnimation()
        } else {
            refreshAppearance()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    // MARK: - Configuration

    func configure(
        style: Style? = nil,
        agentSource: String?,
        isVisualAgent: Bool = false,
        visualStatus: TabRailVisualStatus,
        isSelected: Bool,
        tabColor: TerminalTabColor,
        compactSelectedTint: NSColor? = nil
    ) {
        if let style {
            self.style = style
        }
        self.agentSource = agentSource
        self.isVisualAgent = isVisualAgent
        self.visualStatus = visualStatus
        self.isSelectedVisual = isSelected
        self.tabColor = tabColor
        self.compactSelectedTint = compactSelectedTint
        refreshAppearance()
        needsLayout = true
    }

    func applySelection(_ selected: Bool, compactSelectedTint: NSColor? = nil) {
        guard isSelectedVisual != selected || self.compactSelectedTint != compactSelectedTint else {
            return
        }
        isSelectedVisual = selected
        if let compactSelectedTint {
            self.compactSelectedTint = compactSelectedTint
        }
        refreshAppearance()
    }

    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)

            let isDark = TabRailAdaptiveColor.isDarkAppearance(effectiveAppearance)
            let isWorking = visualStatus == .working
            let isReclaimed = visualStatus == .hibernated || visualStatus == .restoredDeferred

            updateIconImage(isDark: isDark, isWorking: isWorking, isReclaimed: isReclaimed)
            updateTerminalStamp(isDark: isDark, isReclaimed: isReclaimed)
            updateStatusOverlays(isDark: isDark, isWorking: isWorking)

            CATransaction.commit()
        }
        needsLayout = true
    }

    // MARK: - Appearance Helpers

    private var showsTerminalAgentStamp: Bool {
        guard let source = agentSource, !source.isEmpty else { return false }
        return !isVisualAgent
    }

    private func updateIconImage(isDark: Bool, isWorking: Bool, isReclaimed: Bool) {
        let iconDimension = resolvedIconPointSize(isWorking: isWorking)

        if let source = agentSource, !source.isEmpty {
            iconImageView.image = AgentBrandIconImage.nsImage(
                for: source,
                pointSize: iconDimension,
                isDark: isDark
            )
            iconImageView.contentTintColor = nil
        } else {
            let symbolPointSize: CGFloat
            switch style {
            case .expandedRow:
                symbolPointSize = isWorking ? 10.5 : 11.5
            case .compactTile(let isSubGroup):
                if isWorking {
                    symbolPointSize = isSubGroup ? 10.0 : 11.5
                } else {
                    symbolPointSize = isSubGroup ? 11.0 : 12.5
                }
            }
            let weight: NSFont.Weight = isSelectedVisual ? .medium : .regular
            iconImageView.image = AgentBrandIconImage.terminalWireframeImage(
                pointSize: symbolPointSize,
                weight: weight
            )
            if isSelectedVisual {
                if case .compactTile = style, let compactTint = compactSelectedTint {
                    iconImageView.contentTintColor = compactTint
                } else {
                    iconImageView.contentTintColor = AdeckHighlight.nsForeground
                }
            } else if visualStatus == .hibernated {
                iconImageView.contentTintColor = NSColor.systemIndigo.withAlphaComponent(0.85)
            } else {
                iconImageView.contentTintColor = NSColor.secondaryLabelColor.withAlphaComponent(0.82)
            }
        }

        iconImageView.alphaValue = isReclaimed ? 0.48 : 1.0
    }

    private func updateTerminalStamp(isDark: Bool, isReclaimed: Bool) {
        guard showsTerminalAgentStamp else {
            terminalStampLayer.isHidden = true
            return
        }
        terminalStampLayer.isHidden = false
        terminalStampLayer.opacity = isReclaimed ? 0.55 : 1.0

        let bgColor = isDark
            ? NSColor(srgbRed: 0.149, green: 0.165, blue: 0.200, alpha: 1.0)
            : NSColor(srgbRed: 0.200, green: 0.255, blue: 0.333, alpha: 1.0)
        let glyphColor = isDark
            ? NSColor.white.withAlphaComponent(0.90)
            : NSColor.white

        terminalStampLayer.backgroundColor = bgColor.cgColor
        terminalStampLayer.borderWidth = 1.1
        terminalStampLayer.borderColor = resolvedCutoutCGColor(isDark: isDark)
        terminalStampGlyphLayer.strokeColor = glyphColor.cgColor
    }

    private func updateStatusOverlays(isDark: Bool, isWorking: Bool) {
        let dotColor = TabRailAdaptiveColor.runningGreenNSColor.cgColor
        whisperDotsContainerLayer.isHidden = !isWorking
        for dot in whisperDotLayers {
            dot.backgroundColor = dotColor
        }

        if isWorking {
            if window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                startWhisperAnimationIfNeeded()
            } else {
                stopWhisperAnimation()
                let staticOpacities: [Float] = [0.42, 0.72, 0.96]
                for (idx, dot) in whisperDotLayers.enumerated() {
                    dot.opacity = staticOpacities[idx]
                }
            }
        } else {
            stopWhisperAnimation()
        }

        // Compact tiles display static status dots on the outer tile's corner,
        // so only expanded rows draw bottom-left corner badges directly on the icon.
        guard case .expandedRow = style else {
            cornerDotLayer.isHidden = true
            cornerBadgeBackdrop.isHidden = true
            return
        }

        let cutoutColor = resolvedCutoutCGColor(isDark: isDark)

        switch visualStatus {
        case .attention:
            cornerDotLayer.isHidden = false
            cornerDotLayer.backgroundColor = TabRailAdaptiveColor.attentionRedNSColor.cgColor
            cornerDotLayer.borderWidth = 1.3
            cornerDotLayer.borderColor = cutoutColor
            cornerBadgeBackdrop.isHidden = true

        case .completed:
            cornerDotLayer.isHidden = false
            cornerDotLayer.backgroundColor = TabRailAdaptiveColor.runningGreenNSColor.cgColor
            cornerDotLayer.borderWidth = 1.3
            cornerDotLayer.borderColor = cutoutColor
            cornerBadgeBackdrop.isHidden = true

        case .bell:
            cornerDotLayer.isHidden = false
            cornerDotLayer.backgroundColor = TabRailAdaptiveColor.bellNSColor.cgColor
            cornerDotLayer.borderWidth = 1.3
            cornerDotLayer.borderColor = cutoutColor
            cornerBadgeBackdrop.isHidden = true

        case .hibernated:
            cornerDotLayer.isHidden = true
            cornerBadgeBackdrop.isHidden = false
            cornerBadgeBackdrop.layer?.backgroundColor = cutoutColor
            cornerBadgeSymbol.image = NSImage(systemSymbolName: "moon.zzz.fill", accessibilityDescription: nil)
            cornerBadgeSymbol.symbolConfiguration = .init(pointSize: 6.0, weight: .semibold)
            cornerBadgeSymbol.contentTintColor = .systemIndigo

        case .restoredDeferred:
            cornerDotLayer.isHidden = true
            cornerBadgeBackdrop.isHidden = false
            cornerBadgeBackdrop.layer?.backgroundColor = cutoutColor
            cornerBadgeSymbol.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
            cornerBadgeSymbol.symbolConfiguration = .init(pointSize: 6.0, weight: .semibold)
            cornerBadgeSymbol.contentTintColor = (tabColor.adaptiveGroupColor ?? .secondaryLabelColor)
                .withAlphaComponent(0.9)

        case .tabColorAccent:
            if let color = tabColor.adaptiveGroupColor {
                cornerDotLayer.isHidden = false
                cornerDotLayer.backgroundColor = color.cgColor
                cornerDotLayer.borderWidth = 1.2
                cornerDotLayer.borderColor = cutoutColor
            } else {
                cornerDotLayer.isHidden = true
            }
            cornerBadgeBackdrop.isHidden = true

        case .working, .idle:
            cornerDotLayer.isHidden = true
            cornerBadgeBackdrop.isHidden = true
        }
    }

    private func resolvedIconPointSize(isWorking: Bool) -> CGFloat {
        switch style {
        case .expandedRow:
            return isWorking ? 13.0 : 14.0
        case .compactTile(let isSubGroup):
            if isWorking {
                return isSubGroup ? 12.5 : 14.5
            }
            return isSubGroup ? 14.0 : 16.0
        }
    }

    private func resolvedCutoutCGColor(isDark: Bool) -> CGColor {
        let base = NSColor.underPageBackgroundColor.usingColorSpace(.sRGB)
            ?? (isDark
                ? NSColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 1)
                : NSColor(srgbRed: 0.93, green: 0.93, blue: 0.95, alpha: 1))
        if isSelectedVisual {
            let tint: NSColor
            if case .compactTile = style, let compactTint = compactSelectedTint?.usingColorSpace(.sRGB) {
                tint = compactTint
            } else {
                tint = AdeckHighlight.nsAccent.usingColorSpace(.sRGB) ?? base
            }
            return (base.blended(withFraction: 0.16, of: tint) ?? base).cgColor
        }
        return base.cgColor
    }

    private func startWhisperAnimationIfNeeded() {
        guard !isWhisperAnimating else { return }
        let ease = CAMediaTimingFunction(name: .easeInEaseOut)
        let linear = CAMediaTimingFunction(name: .linear)

        for (idx, dot) in whisperDotLayers.enumerated() {
            let pulse = CAKeyframeAnimation(keyPath: "opacity")
            pulse.values = [0.24, 0.96, 0.24, 0.24]
            pulse.keyTimes = [0.0, 0.35, 0.80, 1.0]
            pulse.timingFunctions = [ease, ease, linear]
            pulse.duration = Self.whisperDuration
            pulse.repeatCount = .infinity
            pulse.isRemovedOnCompletion = false
            // Shift each subsequent dot forward in phase so the wave flows left-to-right
            // immediately on frame 0 without an initial freeze.
            let phaseDelay = Self.whisperStagger * Double(idx)
            pulse.timeOffset = phaseDelay == 0 ? 0 : (Self.whisperDuration - phaseDelay)
            dot.opacity = 0.24
            dot.add(pulse, forKey: Self.whisperAnimationKey)
        }
        isWhisperAnimating = true
    }

    private func stopWhisperAnimation() {
        guard isWhisperAnimating else { return }
        for dot in whisperDotLayers {
            dot.removeAnimation(forKey: Self.whisperAnimationKey)
            dot.opacity = 1.0
        }
        isWhisperAnimating = false
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        let b = bounds
        guard b.width > 0, b.height > 0 else { return }

        let isWorking = visualStatus == .working
        let iconDim = resolvedIconPointSize(isWorking: isWorking)
        let iconX = floor((b.width - iconDim) * 0.5)
        let iconY: CGFloat
        if isWorking {
            switch style {
            case .expandedRow:
                iconY = 1.0
            case .compactTile(let isSubGroup):
                iconY = isSubGroup ? 1.5 : 2.5
            }
        } else {
            iconY = floor((b.height - iconDim) * 0.5)
        }
        let iconFrame = CGRect(x: iconX, y: iconY, width: iconDim, height: iconDim)
        iconImageView.frame = iconFrame

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // 1. Bottom-right `>_` micro-stamp (Terminal-mode Agents only)
        let stampW: CGFloat
        let stampH: CGFloat
        switch style {
        case .expandedRow:
            stampW = isWorking ? 9.5 : 10.0
            stampH = isWorking ? 7.0 : 7.5
        case .compactTile(let isSubGroup):
            stampW = isSubGroup ? 9.0 : 10.0
            stampH = isSubGroup ? 6.5 : 7.5
        }
        let stampFrame = CGRect(
            x: iconFrame.maxX - stampW + 3.0,
            y: iconFrame.maxY - stampH + (isWorking ? 1.0 : 1.5),
            width: stampW,
            height: stampH
        )
        terminalStampLayer.frame = stampFrame
        terminalStampLayer.cornerRadius = 2.2
        terminalStampGlyphLayer.frame = terminalStampLayer.bounds
        terminalStampGlyphLayer.lineWidth = 1.1
        terminalStampGlyphLayer.path = Self.makeMicroPromptPath(in: terminalStampLayer.bounds)

        // 2. Directly below icon: 3 green whisper dots when `.working`
        let dotD: CGFloat
        let dotGap: CGFloat
        let underGap: CGFloat
        switch style {
        case .expandedRow:
            dotD = 2.5
            dotGap = 2.1
            underGap = 3.5
        case .compactTile(let isSubGroup):
            dotD = isSubGroup ? 2.3 : 2.6
            dotGap = isSubGroup ? 2.0 : 2.3
            underGap = isSubGroup ? 3.0 : 3.5
        }
        let dotsTotalW = dotD * 3 + dotGap * 2
        let dotsX = floor((b.width - dotsTotalW) * 0.5)
        let dotsY = min(b.height - dotD, iconFrame.maxY + underGap)
        whisperDotsContainerLayer.frame = CGRect(x: dotsX, y: dotsY, width: dotsTotalW, height: dotD)
        for (idx, dot) in whisperDotLayers.enumerated() {
            dot.frame = CGRect(x: CGFloat(idx) * (dotD + dotGap), y: 0, width: dotD, height: dotD)
            dot.cornerRadius = dotD * 0.5
        }

        // 3. Bottom-left static status dot (expanded rows) — opposite corner from `>_` stamp
        let cornerDotSize: CGFloat = visualStatus == .tabColorAccent ? 5.5 : 6.5
        cornerDotLayer.frame = CGRect(
            x: iconFrame.minX - 2.0,
            y: iconFrame.maxY - cornerDotSize + 1.5,
            width: cornerDotSize,
            height: cornerDotSize
        )
        cornerDotLayer.cornerRadius = cornerDotSize * 0.5

        // 4. Bottom-left reclaimed micro-symbol (moon / clock)
        let badgeSize: CGFloat = 8.5
        cornerBadgeBackdrop.frame = CGRect(
            x: iconFrame.minX - 2.5,
            y: iconFrame.maxY - badgeSize + 1.5,
            width: badgeSize,
            height: badgeSize
        )
        cornerBadgeBackdrop.layer?.cornerRadius = badgeSize * 0.5
        cornerBadgeSymbol.frame = cornerBadgeBackdrop.bounds.insetBy(dx: 1.0, dy: 1.0)

        CATransaction.commit()
    }

    private static func makeMicroPromptPath(in bounds: CGRect) -> CGPath {
        let w = bounds.width
        let h = bounds.height
        let path = CGMutablePath()
        // Crisp `>` chevron
        path.move(to: CGPoint(x: w * 0.24, y: h * 0.28))
        path.addLine(to: CGPoint(x: w * 0.45, y: h * 0.50))
        path.addLine(to: CGPoint(x: w * 0.24, y: h * 0.72))
        // Crisp `_` underscore
        path.move(to: CGPoint(x: w * 0.54, y: h * 0.72))
        path.addLine(to: CGPoint(x: w * 0.78, y: h * 0.72))
        return path
    }
}

/// SwiftUI mirror of the crisp bottom-right `>_` micro-stamp rendered on
/// Terminal-mode Agent rows in `TabRailIdentityBadgeView`.
struct TabRailTerminalMicroStampView: View {
    let isSelected: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let bg = isDark
            ? Color(red: 0.149, green: 0.165, blue: 0.200)
            : Color(red: 0.200, green: 0.255, blue: 0.333)
        let cutout = isSelected
            ? Color(nsColor: .underPageBackgroundColor).opacity(0.95)
            : Color(nsColor: .underPageBackgroundColor)

        Canvas { context, size in
            let w = size.width
            let h = size.height
            var path = Path()
            path.move(to: CGPoint(x: w * 0.24, y: h * 0.28))
            path.addLine(to: CGPoint(x: w * 0.45, y: h * 0.50))
            path.addLine(to: CGPoint(x: w * 0.24, y: h * 0.72))
            path.move(to: CGPoint(x: w * 0.54, y: h * 0.72))
            path.addLine(to: CGPoint(x: w * 0.78, y: h * 0.72))
            context.stroke(
                path,
                with: .color(.white.opacity(isDark ? 0.90 : 1.0)),
                style: StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round)
            )
        }
        .frame(width: 10, height: 7.5)
        .background(bg, in: RoundedRectangle(cornerRadius: 2.2, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                .stroke(cutout, lineWidth: 1.1)
        )
    }
}
#endif
