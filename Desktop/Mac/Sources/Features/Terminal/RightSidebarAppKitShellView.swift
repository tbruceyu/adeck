#if os(macOS)
import AppKit
import AdeckHUD
import Combine
import SwiftUI

/// Pure AppKit outer shell for the single shared Right Sidebar instance owned by
/// `TabGroupChromeCoordinator`. Delegates the exact `.ultraThinMaterial` +
/// translucent accent/depth gradient directly to the single shared SwiftUI
/// `RightSidebarContentAdapterView` so it blends identically with
/// `TerminalWindow.backgroundColor` just like original `RightVerticalSidebar`.
@MainActor
final class RightSidebarAppKitShellView: NSView {
    let state: SharedRightSidebarState

    private let contentHostingView: NSHostingView<RightSidebarContentAdapterView>

    init(state: SharedRightSidebarState) {
        self.state = state
        self.contentHostingView = NSHostingView(rootView: RightSidebarContentAdapterView(state: state))
        super.init(frame: .zero)

        wantsLayer = true
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .vertical)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        contentHostingView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        contentHostingView.setContentHuggingPriority(.defaultLow, for: .vertical)
        contentHostingView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        contentHostingView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        addSubview(contentHostingView)

        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Right sidebar"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func isAccessibilityElement() -> Bool { false }

    override func layout() {
        super.layout()
        contentHostingView.frame = bounds
    }
}

private struct RightSidebarContentAdapterView: View {
    @ObservedObject var state: SharedRightSidebarState

    var body: some View {
        SharedRightSidebarContentView(state: state)
            .environment(\.adeckAutoFocusReassertsOnReappear, false)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.ultraThinMaterial, ignoresSafeAreaEdges: [])
            .background(
                LinearGradient(
                    colors: [
                        AdeckHighlight.accent.opacity(0.035),
                        Color.clear,
                        Color.black.opacity(0.025),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                ignoresSafeAreaEdges: []
            )
    }
}
#endif
