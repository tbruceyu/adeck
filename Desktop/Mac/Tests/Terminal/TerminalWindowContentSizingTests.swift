import AppKit
import SwiftUI
import Testing
@testable import Adeck

@Suite
@MainActor
struct TerminalWindowContentSizingTests {
    @Test
    func contentCannotSetWindowMinimumOrMaximumSize() {
        let hostingView = NSHostingView(rootView: Text(verbatim: "Terminal"))
        let container = NSView()
        TerminalWindowContentSizing.configure(hostingView: hostingView, container: container)

        #expect(hostingView.sizingOptions == [.intrinsicContentSize])
        for view in [hostingView, container] {
            for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
                #expect(view.contentHuggingPriority(for: axis) < .windowSizeStayPut)
                #expect(view.contentCompressionResistancePriority(for: axis) < .windowSizeStayPut)
            }
        }
    }

    @Test
    func longContentUpdatesKeepOuterFrameAndExplicitSizeMeasurements() {
        _ = NSApplication.shared
        let hostingView = NSHostingView(rootView: Text(verbatim: "Terminal"))
        let container = MeasuringContainer(hostingView: hostingView)
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 200, width: 700, height: 400),
            styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = container
        window.setContentSize(NSSize(width: 700, height: 400))
        window.layoutIfNeeded()
        let frame = window.frame

        hostingView.rootView = Text(verbatim: String(repeating: "long terminal title ", count: 100))
        hostingView.invalidateIntrinsicContentSize()
        container.invalidateIntrinsicContentSize()
        container.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()

        #expect(window.frame == frame)
        #expect(container.intrinsicContentSize.width > 0)
        #expect(container.intrinsicContentSize.height > 0)
    }

    @Test
    func centeredTitleLabelNeverWidensWindowOnLongDirectoryChange() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 200, width: 900, height: 600),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        defer { window.close() }

        let titlebarView = try #require(
            window.contentView?.superview?.firstDescendant(withClassName: "NSTitlebarView")
        )
        let label = CenteredTerminalTitleLabel(title: "short")
        #expect(label.contentCompressionResistancePriority(for: .horizontal) < .windowSizeStayPut)
        #expect(label.usesSingleLineMode)
        #expect(label.lineBreakMode == .byTruncatingMiddle)
        label.install(in: titlebarView)
        window.layoutIfNeeded()
        let initialFrame = window.frame

        let longDirectoryTitle =
            "dev@MacBook-Pro:~/.cache/Projects/c5f5d95782905dd4faf0b07449cb3f08/bazel_build/c5f5d95782905dd4faf0b07449cb3f08"
        window.title = longDirectoryTitle
        label.stringValue = longDirectoryTitle
        window.layoutIfNeeded()

        #expect(window.frame == initialFrame)
        #expect(label.frame.width <= titlebarView.bounds.width * 0.65 + 1)
    }

    @Test
    func centeredTitleLabelClearsRightBarAndUpdatePillWithoutPrematureCrushing() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 200, width: 1000, height: 600),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        defer { window.close() }

        let titlebarView = try #require(
            window.contentView?.superview?.firstDescendant(withClassName: "NSTitlebarView")
        )
        let label = CenteredTerminalTitleLabel(title: "adeck1")
        label.lineBreakMode = .byTruncatingTail
        label.install(in: titlebarView)

        let leading = TerminalWindow.TitlebarLayout.leadingTitleInset(
            showsLeftSidebarButton: true,
            hidesWindowButtons: false
        )
        let trailing = TerminalWindow.TitlebarLayout.trailingTitleInset(
            measuredControlsWidth: 182,
            updatePillWidth: 216,
            supportsUpdateAccessory: true,
            includesResetZoomAccessory: false,
            isSurfaceZoomed: false
        )
        label.updateLeadingInset(leading)
        label.updateTrailingInset(trailing)
        window.layoutIfNeeded()
        let initialFrame = window.frame

        // Short title remains centered in the window when it fits inside the safe region.
        #expect(abs(label.frame.midX - titlebarView.bounds.midX) <= 1.5)
        #expect(label.frame.maxX <= titlebarView.bounds.maxX - trailing + 1)

        // Long title shifts left to use free space before truncating with ellipsis,
        // and never overlaps the right-side controls or update pill.
        let longTitle =
            ".../Projects/Personal/adeck1 -> ◓ 添加图片复制功能 · 这个里面的图片无法复制，点击复制也只复制了提示词。是否有办法能够整体复制？另外我们全局的图片预览等功能，都需要可以复制。"
        label.stringValue = longTitle
        window.layoutIfNeeded()

        #expect(window.frame == initialFrame)
        #expect(label.frame.minX >= leading - 1)
        #expect(label.frame.maxX <= titlebarView.bounds.maxX - trailing + 1)
        #expect(label.frame.width >= 350)
        #expect(label.lineBreakMode == .byTruncatingTail)
        #expect(label.cell?.truncatesLastVisibleLine == true)
    }

    @Test
    func centeredTitleLabelCollapsesCleanlyWhenWindowNarrowerThanTitlebarControls() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 200, width: 480, height: 400),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        defer { window.close() }

        let titlebarView = try #require(
            window.contentView?.superview?.firstDescendant(withClassName: "NSTitlebarView")
        )
        let label = CenteredTerminalTitleLabel(
            title: ".../Projects/Personal/adeck1 -> Very Long Title That Must Not Overlap"
        )
        label.lineBreakMode = .byTruncatingTail
        label.install(in: titlebarView)
        label.updateLeadingInset(124)
        label.updateTrailingInset(428)
        let initialFrame = window.frame
        window.layoutIfNeeded()

        #expect(window.frame == initialFrame)
        #expect(label.frame.width <= 0.5)
    }

    @Test
    func titlebarLayoutAccountsForRightControlsUpdatePillZoomAndMeasuredOccupancy() {
        let leadingWithSidebar = TerminalWindow.TitlebarLayout.leadingTitleInset(
            showsLeftSidebarButton: true,
            hidesWindowButtons: false
        )
        let leadingTrafficLightsOnly = TerminalWindow.TitlebarLayout.leadingTitleInset(
            showsLeftSidebarButton: false,
            hidesWindowButtons: false
        )
        let leadingNoButtons = TerminalWindow.TitlebarLayout.leadingTitleInset(
            showsLeftSidebarButton: false,
            hidesWindowButtons: true
        )
        #expect(leadingWithSidebar == 124)
        #expect(leadingTrafficLightsOnly == 90)
        #expect(leadingNoButtons == 16)

        let controlsOnly = TerminalWindow.TitlebarLayout.trailingTitleInset(
            measuredControlsWidth: 182,
            updatePillWidth: 0,
            supportsUpdateAccessory: true,
            includesResetZoomAccessory: false,
            isSurfaceZoomed: false
        )
        #expect(controlsOnly == 204)

        let withUpdatePill = TerminalWindow.TitlebarLayout.trailingTitleInset(
            measuredControlsWidth: 182,
            updatePillWidth: 216,
            supportsUpdateAccessory: true,
            includesResetZoomAccessory: false,
            isSurfaceZoomed: false
        )
        #expect(withUpdatePill == 428)

        let unsupportedUpdate = TerminalWindow.TitlebarLayout.trailingTitleInset(
            measuredControlsWidth: 182,
            updatePillWidth: 216,
            supportsUpdateAccessory: false,
            includesResetZoomAccessory: false,
            isSurfaceZoomed: false
        )
        #expect(unsupportedUpdate == controlsOnly)

        let withZoom = TerminalWindow.TitlebarLayout.trailingTitleInset(
            measuredControlsWidth: 182,
            updatePillWidth: 216,
            supportsUpdateAccessory: true,
            includesResetZoomAccessory: true,
            isSurfaceZoomed: true
        )
        #expect(withZoom == withUpdatePill + 30)

        let withWiderMeasuredFrame = TerminalWindow.TitlebarLayout.trailingTitleInset(
            measuredControlsWidth: 182,
            updatePillWidth: 216,
            supportsUpdateAccessory: true,
            includesResetZoomAccessory: false,
            isSurfaceZoomed: false,
            measuredRightOccupancy: 440
        )
        #expect(withWiderMeasuredFrame == 452)
    }

    @Test
    func terminalWindowUpdatesCenteredTitleImmediatelyWhenPublishedRightWidthsChange() throws {
        _ = NSApplication.shared
        let window = TerminalWindow(
            contentRect: NSRect(x: 100, y: 200, width: 1200, height: 600),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        window.title =
            ".../Projects/Personal/adeck1 -> ◓ 添加图片复制功能 · 这个里面的图片无法复制，点击复制也只复制了提示词。是否有办法能够整体复制？另外我们全局的图片预览等功能，都需要可以复制。"
        window.enableVerticalSidebarTitlebarControls()
        window.layoutIfNeeded()

        let titlebarView = try #require(
            window.titlebarContainer?.firstDescendant(withClassName: "NSTitlebarView")
        )
        let label = try #require(
            titlebarView.subviews.first(where: { $0 is CenteredTerminalTitleLabel }) as? CenteredTerminalTitleLabel
        )
        #expect(label.lineBreakMode == .byTruncatingTail)

        // Updating right controls width and then update pill width must take
        // effect immediately on the same Combine delivery (no `@Published`
        // `willSet` one-step-behind lag).
        window.titlebarViewModel.rightTitlebarControlsWidth = 190
        window.titlebarViewModel.updatePillWidth = 220
        window.layoutIfNeeded()

        let expectedTrailing = TerminalWindow.TitlebarLayout.trailingTitleInset(
            measuredControlsWidth: 190,
            updatePillWidth: 220,
            supportsUpdateAccessory: true,
            includesResetZoomAccessory: false,
            isSurfaceZoomed: false
        )
        #expect(label.frame.maxX <= titlebarView.bounds.maxX - expectedTrailing + 1)

        // Dismissing the update pill immediately allows the title to reclaim space.
        let widthWithPill = label.frame.width
        window.titlebarViewModel.updatePillWidth = 0
        window.layoutIfNeeded()
        #expect(label.frame.width > widthWithPill)
    }
}

@MainActor
private final class MeasuringContainer: NSView {
    let hostingView: NSHostingView<Text>

    override var intrinsicContentSize: NSSize { hostingView.intrinsicContentSize }

    init(hostingView: NSHostingView<Text>) {
        self.hostingView = hostingView
        super.init(frame: .zero)
        TerminalWindowContentSizing.configure(hostingView: hostingView, container: self)
        addSubview(hostingView)
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
