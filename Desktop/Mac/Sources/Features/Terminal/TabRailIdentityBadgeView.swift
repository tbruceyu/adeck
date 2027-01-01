#if os(macOS)
import AdeckHUD
import AppKit
import QuartzCore

/// Reusable pure-AppKit leading icon & status composite view for left-sidebar
/// tab rows and compact tiles (Scheme 1: Orbital Running Ring + Static Corner Badge).
///
/// Renders either a cached AI Coding Agent brand icon (`AgentBrandIconImage`) or
/// the wireframe Terminal SF Symbol (`terminal`), paired with at most one visual
/// status indicator:
/// - `.working` -> GPU-composited green orbital ring wrapping the icon (zero occlusion)
/// - `.attention` -> red corner dot with surface cutout halo
/// - `.unseenOrBell` -> yellow/amber corner dot (`bellNSColor`) with surface cutout halo
/// - `.hibernated` -> 48% dimmed icon + tiny indigo moon corner badge
/// - `.restoredDeferred` -> 48% dimmed icon + tiny muted clock corner badge
/// - `.tabColorAccent` -> subtle custom tab-color corner dot
/// - `.idle` -> pure identity icon only
@MainActor
final class TabRailIdentityBadgeView: NSView {
    enum Style {
        /// Expanded sidebar row (`18x18` layout frame; `14x14` resting icon).
        case expandedRow
        /// Compact collapsed rail tile (`22x22` layout frame; `16x16` resting icon,
        /// delegating static corner dots to the outer tile's top-right status dot).
        case compactTile(isSubGroup: Bool)
    }

    private let iconImageView = NSImageView(frame: .zero)
    private let orbitalContainerLayer = CALayer()
    private let orbitalTrackLayer = CAShapeLayer()
    private let orbitalArcLayer = CAShapeLayer()
    private let cornerDotLayer = CALayer()
    private let cornerBadgeBackdrop = NSView(frame: .zero)
    private let cornerBadgeSymbol = NSImageView(frame: .zero)

    private var style: Style
    private(set) var agentSource: String?
    private(set) var visualStatus: TabRailVisualStatus = .idle
    private var isSelectedVisual = false
    private var tabColor: TerminalTabColor = .none
    private var compactSelectedTint: NSColor?
    private var isOrbitalAnimating = false

    private static let orbitalAnimationKey = "adeck.tabRail.orbitalSpin"

    var isShowingOrbitalRingForTesting: Bool {
        !orbitalContainerLayer.isHidden
    }

    var isShowingCornerDotForTesting: Bool {
        !cornerDotLayer.isHidden
    }

    var isShowingCornerSymbolForTesting: Bool {
        !cornerBadgeBackdrop.isHidden
    }

    var displayedImageForTesting: NSImage? {
        iconImageView.image
    }

    init(style: Style = .expandedRow) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false

        orbitalContainerLayer.isHidden = true
        orbitalTrackLayer.fillColor = NSColor.clear.cgColor
        orbitalArcLayer.fillColor = NSColor.clear.cgColor
        orbitalArcLayer.lineCap = .round
        orbitalContainerLayer.addSublayer(orbitalTrackLayer)
        orbitalContainerLayer.addSublayer(orbitalArcLayer)
        layer?.addSublayer(orbitalContainerLayer)

        iconImageView.imageScaling = .scaleProportionallyDown
        addSubview(iconImageView)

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
            stopOrbitalAnimation()
        } else {
            refreshAppearance()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func configure(
        style: Style? = nil,
        agentSource: String?,
        visualStatus: TabRailVisualStatus,
        isSelected: Bool,
        tabColor: TerminalTabColor,
        compactSelectedTint: NSColor? = nil
    ) {
        if let style {
            self.style = style
        }
        self.agentSource = agentSource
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
            updateStatusOverlays(isDark: isDark, isWorking: isWorking)

            CATransaction.commit()
        }
        needsLayout = true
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
                symbolPointSize = isWorking ? 9.5 : 11.5
            case .compactTile(let isSubGroup):
                if isWorking {
                    symbolPointSize = isSubGroup ? 9.5 : 11.0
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

    private func updateStatusOverlays(isDark: Bool, isWorking: Bool) {
        let ringColor = TabRailAdaptiveColor.runningGreenNSColor
        orbitalContainerLayer.isHidden = !isWorking
        orbitalTrackLayer.strokeColor = ringColor.withAlphaComponent(isDark ? 0.24 : 0.22).cgColor
        orbitalArcLayer.strokeColor = ringColor.cgColor

        if isWorking && window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            startOrbitalAnimationIfNeeded()
        } else {
            stopOrbitalAnimation()
        }

        // Compact tiles display static status dots on the outer tile's top-right corner,
        // so only expanded rows draw bottom-right corner badges directly on the icon.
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

        case .unseenOrBell:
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
            cornerBadgeSymbol.symbolConfiguration = .init(pointSize: 6.5, weight: .semibold)
            cornerBadgeSymbol.contentTintColor = .systemIndigo

        case .restoredDeferred:
            cornerDotLayer.isHidden = true
            cornerBadgeBackdrop.isHidden = false
            cornerBadgeBackdrop.layer?.backgroundColor = cutoutColor
            cornerBadgeSymbol.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
            cornerBadgeSymbol.symbolConfiguration = .init(pointSize: 6.5, weight: .semibold)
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
            return isWorking ? 11.0 : 14.0
        case .compactTile(let isSubGroup):
            if isWorking {
                return isSubGroup ? 11.5 : 13.5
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
            let accent = AdeckHighlight.nsAccent.usingColorSpace(.sRGB) ?? base
            return (base.blended(withFraction: 0.14, of: accent) ?? base).cgColor
        }
        return base.cgColor
    }

    private func startOrbitalAnimationIfNeeded() {
        guard !isOrbitalAnimating else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0.0
        spin.toValue = CGFloat.pi * 2.0
        spin.duration = 0.9
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        orbitalContainerLayer.add(spin, forKey: Self.orbitalAnimationKey)
        isOrbitalAnimating = true
    }

    private func stopOrbitalAnimation() {
        guard isOrbitalAnimating else { return }
        orbitalContainerLayer.removeAnimation(forKey: Self.orbitalAnimationKey)
        isOrbitalAnimating = false
    }

    override func layout() {
        super.layout()
        let b = bounds
        guard b.width > 0, b.height > 0 else { return }

        let isWorking = visualStatus == .working
        let iconDim = resolvedIconPointSize(isWorking: isWorking)
        iconImageView.frame = CGRect(
            x: floor((b.width - iconDim) * 0.5),
            y: floor((b.height - iconDim) * 0.5),
            width: iconDim,
            height: iconDim
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        orbitalContainerLayer.bounds = CGRect(x: 0, y: 0, width: b.width, height: b.height)
        orbitalContainerLayer.position = CGPoint(x: b.midX, y: b.midY)

        let lineWidth: CGFloat
        switch style {
        case .expandedRow: lineWidth = 1.4
        case .compactTile: lineWidth = 1.55
        }
        let ringRadius = min(b.width, b.height) * 0.5 - lineWidth * 0.5
        let center = CGPoint(x: b.width * 0.5, y: b.height * 0.5)

        let trackPath = CGMutablePath()
        trackPath.addArc(
            center: center,
            radius: max(1, ringRadius),
            startAngle: 0,
            endAngle: CGFloat.pi * 2.0,
            clockwise: false
        )
        orbitalTrackLayer.frame = orbitalContainerLayer.bounds
        orbitalTrackLayer.lineWidth = lineWidth
        orbitalTrackLayer.path = trackPath

        let arcPath = CGMutablePath()
        arcPath.addArc(
            center: center,
            radius: max(1, ringRadius),
            startAngle: -.pi * 0.5,
            endAngle: -.pi * 0.5 + CGFloat.pi * 0.68,
            clockwise: false
        )
        orbitalArcLayer.frame = orbitalContainerLayer.bounds
        orbitalArcLayer.lineWidth = lineWidth
        orbitalArcLayer.path = arcPath

        let dotSize: CGFloat = visualStatus == .tabColorAccent ? 5.5 : 6.5
        cornerDotLayer.frame = CGRect(
            x: b.width - dotSize + 0.5,
            y: b.height - dotSize + 0.5,
            width: dotSize,
            height: dotSize
        )
        cornerDotLayer.cornerRadius = dotSize * 0.5

        let badgeSize: CGFloat = 9.5
        cornerBadgeBackdrop.frame = CGRect(
            x: b.width - badgeSize + 1.0,
            y: b.height - badgeSize + 1.0,
            width: badgeSize,
            height: badgeSize
        )
        cornerBadgeBackdrop.layer?.cornerRadius = badgeSize * 0.5
        cornerBadgeSymbol.frame = cornerBadgeBackdrop.bounds.insetBy(dx: 1.0, dy: 1.0)

        CATransaction.commit()
    }
}
#endif
