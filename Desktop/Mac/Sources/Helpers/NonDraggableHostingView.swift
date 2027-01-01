import SwiftUI

/// An NSHostingView subclass that prevents window dragging when clicking on the view.
///
/// By default, NSHostingViews in the titlebar allow the window to be dragged when
/// clicked. This subclass overrides `mouseDownCanMoveWindow` to return false,
/// preventing the window from being dragged when the user clicks on this view.
///
/// This is useful for titlebar accessories that contain interactive elements
/// (buttons, links, etc.) where you don't want accidental window dragging.
class NonDraggableHostingView<Content: View>: NSHostingView<Content> {
    /// Invoked asynchronously on the main queue whenever the hosted view's
    /// width or distance from its superview's trailing edge changes by at least
    /// 0.5pt. Comparing trailing occupancy instead of raw `frame.minX` avoids
    /// spurious callbacks during live window resizing when control widths stay
    /// constant.
    var onLayout: (() -> Void)?

    private var lastReportedWidth: CGFloat = -1
    private var lastReportedTrailingOccupancy: CGFloat = -1
    private var layoutCallbackScheduled = false

    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        lastReportedWidth = -1
        lastReportedTrailingOccupancy = -1
    }

    override func layout() {
        super.layout()
        guard onLayout != nil else { return }
        let width = frame.width
        let trailingOccupancy = superview.map { $0.bounds.maxX - frame.minX } ?? width
        guard abs(width - lastReportedWidth) >= 0.5
            || abs(trailingOccupancy - lastReportedTrailingOccupancy) >= 0.5 else {
            return
        }
        lastReportedWidth = width
        lastReportedTrailingOccupancy = trailingOccupancy
        guard !layoutCallbackScheduled else { return }
        layoutCallbackScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.layoutCallbackScheduled = false
            self.onLayout?()
        }
    }
}
