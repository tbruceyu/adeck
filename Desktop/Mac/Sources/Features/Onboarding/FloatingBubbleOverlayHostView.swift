#if os(macOS)
import AppKit
import SwiftUI

/// Compact pass-through AppKit container for mounting `FloatingBubbleCapsuleView`
/// inside `TerminalWorkspaceHostView`.
///
/// Sized strictly to the bubble's own `fittingSize` (clamped to the host center
/// pane width) so pointer events outside the capsule always pass unobstructed to
/// the terminal surface underneath.
@MainActor
final class FloatingBubbleOverlayHostView: NSView {
    private let hostingView: NSHostingView<FloatingBubbleCapsuleView>

    init(rootView: FloatingBubbleCapsuleView) {
        self.hostingView = NSHostingView(rootView: rootView)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(hostingView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func update(rootView: FloatingBubbleCapsuleView) {
        hostingView.rootView = rootView
        needsLayout = true
    }

    func preferredSize(maxWidth: CGFloat) -> NSSize {
        hostingView.layoutSubtreeIfNeeded()
        let raw = hostingView.fittingSize
        let clampedW = min(max(raw.width, 160), max(160, maxWidth))
        let clampedH = max(raw.height, 30)
        return NSSize(width: ceil(clampedW), height: ceil(clampedH))
    }

    override func layout() {
        super.layout()
        hostingView.frame = bounds
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, bounds.contains(point) else { return nil }
        return super.hitTest(point)
    }
}
#endif
