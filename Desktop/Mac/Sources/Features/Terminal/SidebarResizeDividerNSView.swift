#if os(macOS)
import AppKit
import AdeckHUD

/// Native AppKit sidebar resize divider with a 1pt visible hairline and a wider
/// interactive hit target. Replaces SwiftUI `SidebarResizeHandle` + `DragGesture`
/// so dragging updates AppKit layout at 120Hz without triggering SwiftUI diffs.
@MainActor
final class SidebarResizeDividerNSView: NSView {
    static let hitWidth: CGFloat = 7

    var accentColor: NSColor = AdeckHighlight.nsAccent.withAlphaComponent(0.75)
    var hairlineColor: NSColor = NSColor.labelColor.withAlphaComponent(0.09)

    /// Called with `true` when drag starts and `false` when drag ends.
    var onDragStateChange: ((Bool) -> Void)?

    /// Called during drag with the pointer's X coordinate in the superview's coordinate space.
    var onDragPointerX: ((CGFloat) -> Void)?

    private let hairlineLayer = CALayer()
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false
    private var isDragging = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.addSublayer(hairlineLayer)
        updateHairlineAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let lineWidth: CGFloat = (isDragging || isHovered) ? 2 : 1
        let x = floor((bounds.width - lineWidth) * 0.5)
        hairlineLayer.frame = CGRect(x: x, y: 0, width: lineWidth, height: bounds.height)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHairlineAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        NSCursor.resizeLeftRight.set()
        updateHairlineAppearance()
        needsLayout = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        if !isDragging {
            NSCursor.arrow.set()
        }
        updateHairlineAppearance()
        needsLayout = true
    }

    override func mouseDown(with event: NSEvent) {
        guard let superview else { return }
        isDragging = true
        updateHairlineAppearance()
        needsLayout = true
        onDragStateChange?(true)

        let initialPoint = superview.convert(event.locationInWindow, from: nil)
        onDragPointerX?(initialPoint.x)

        // Run a local event tracking loop so fast pointer movement outside the
        // 7pt strip never drops drag events or leaves resize state stuck.
        while let nextEvent = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let point = superview.convert(nextEvent.locationInWindow, from: nil)
            switch nextEvent.type {
            case .leftMouseDragged:
                onDragPointerX?(point.x)
            case .leftMouseUp:
                onDragPointerX?(point.x)
                finishDrag()
                return
            default:
                break
            }
        }
        finishDrag()
    }

    private func finishDrag() {
        guard isDragging else { return }
        isDragging = false
        updateHairlineAppearance()
        needsLayout = true
        onDragStateChange?(false)
        window?.invalidateCursorRects(for: self)
    }

    private func updateHairlineAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if isDragging {
                hairlineLayer.backgroundColor = accentColor.cgColor
            } else if isHovered {
                hairlineLayer.backgroundColor = accentColor.withAlphaComponent(0.55).cgColor
            } else {
                hairlineLayer.backgroundColor = hairlineColor.cgColor
            }
            CATransaction.commit()
        }
    }
}
#endif
