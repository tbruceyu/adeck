import AppKit
import SwiftUI

/// Keep terminal content measurements available for explicit default sizing only.
enum TerminalWindowContentSizing {
    static func configure<Content: View>(hostingView: NSHostingView<Content>, container: NSView) {
        hostingView.sizingOptions = [.intrinsicContentSize]
        for view in [hostingView, container] {
            for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
                view.setContentHuggingPriority(.defaultLow, for: axis)
                view.setContentCompressionResistancePriority(.defaultLow, for: axis)
            }
        }
    }
}
