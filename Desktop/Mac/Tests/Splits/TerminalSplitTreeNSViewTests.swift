import AppKit
import AdeckCore
import GhosttyKit
import IOSurface
import Testing
@testable import Adeck

@Suite(.serialized)
@MainActor
struct TerminalSplitTreeNSViewTests {
    @Test func horizontalAndVerticalSplitGeometryDividesBoundsAccurately() throws {
        let v1 = MockView()
        let v2 = MockView()
        let v3 = MockView()

        var tree = SplitTree<MockView>(view: v1)
        tree = try tree.inserting(view: v2, at: v1, direction: .right)
        tree = try tree.inserting(view: v3, at: v2, direction: .down)

        let bounds = CGRect(x: 0, y: 0, width: 1001, height: 601)
        let items = TerminalSplitTreeNSView.computeLayout(
            root: tree.root,
            zoomed: tree.zoomed,
            in: bounds
        )
        #expect(items.count == 3)

        let f1 = try #require(items.first(where: { $0.view === v1 })?.frame)
        let f2 = try #require(items.first(where: { $0.view === v2 })?.frame)
        let f3 = try #require(items.first(where: { $0.view === v3 })?.frame)

        // Left half takes 500px; 1px divider sits at x=500; right half spans x=501..1001.
        #expect(f1.minX == 0)
        #expect(f1.width == 500)
        #expect(f1.height == 601)

        #expect(f2.minX == 501)
        #expect(f2.width == 500)
        #expect(f2.minY == 0)
        #expect(f2.height == 300)

        #expect(f3.minX == 501)
        #expect(f3.width == 500)
        #expect(f3.minY == 301)
        #expect(f3.height == 300)
    }

    @Test func zoomedSplitExpandsSingleLeafToFullBounds() throws {
        let v1 = MockView()
        let v2 = MockView()
        var tree = SplitTree<MockView>(view: v1)
        tree = try tree.inserting(view: v2, at: v1, direction: .right)
        let zoomed = SplitTree<MockView>(root: tree.root, zoomed: .leaf(view: v2))

        let bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
        let items = TerminalSplitTreeNSView.computeLayout(
            root: zoomed.root,
            zoomed: zoomed.zoomed,
            in: bounds
        )
        #expect(items.count == 1)
        #expect(items[0].view === v2)
        #expect(items[0].frame == bounds)
    }

    @Test func ordinaryTerminalTabUsesPureAppKitCenterFastPath() throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let controller = TerminalController(delegate.ghostty, withSurfaceTree: .init())
        defer { controller.close() }
        let hostView = try #require(controller.workspaceHostView)

        // Without any open embedded tool tabs, the center slot must bypass SwiftUI
        // EmbeddedToolTabSplitWorkspaceView and mount pure AppKit TerminalSplitTreeNSView.
        #expect(hostView.isUsingPureAppKitCenterFastPath)
        #expect(hostView.activeSplitTreeNSView != nil)
        #expect(hostView.centerWorkspaceSlot.isFlipped)
    }

    @Test func surfaceTreeAndRightSidebarSinksConsumeWillSetValuesSynchronously() throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let app = try #require(delegate.ghostty.app)
        let controller = TerminalController(delegate.ghostty, withSurfaceTree: .init())
        let window = try #require(controller.window)
        window.isReleasedWhenClosed = false
        window.setFrame(NSRect(x: 100, y: 100, width: 1200, height: 800), display: false)
        defer { controller.close() }

        let hostView = try #require(controller.workspaceHostView)
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controller, in: window)
        let coord = try #require(TabGroupChromeCoordinatorRegistry.shared.existingCoordinator(for: window))

        #expect(hostView.isUsingPureAppKitCenterFastPath)
        #expect(hostView.activeSplitTreeNSView?.cachedLeafCount == 0)

        // Transitioning from empty tree (as in lazy session restore) to a single leaf
        // must immediately mount the leaf inside `TerminalSplitTreeNSView` without
        // Combine `@Published` `willSet` staleness leaving the canvas blank.
        let surfaceA = Ghostty.SurfaceView(app)
        controller.surfaceTree = SplitTree(view: surfaceA)
        #expect(hostView.activeSplitTreeNSView?.cachedLeafCount == 1)
        #expect(coord.rightSidebarState.surface === surfaceA)

        // Splitting must immediately update `cachedLeafCount` to 2 on the same turn.
        let surfaceB = Ghostty.SurfaceView(app)
        controller.surfaceTree = try controller.surfaceTree.inserting(
            view: surfaceB,
            at: surfaceA,
            direction: .right
        )
        #expect(hostView.activeSplitTreeNSView?.cachedLeafCount == 2)

        // Right-sidebar published mutations must also take effect synchronously.
        controller.rightSidebarSelectedModule = .fileTree
        #expect(coord.rightSidebarState.selectedModule == .fileTree)
        controller.rightSidebarIsExpanded = false
        #expect(coord.rightSidebarState.isExpanded == false)
        controller.rightSidebarIsExpanded = true
        #expect(coord.rightSidebarState.isExpanded == true)

        // Opening and closing an embedded tool tab must toggle between the tool deck
        // and the pure AppKit fast path without 1-update `willSet` lag.
        let opened = controller.embeddedToolDeck.openOrActivate(
            kind: .tokenUsage,
            deduplicationKey: "test-token-usage",
            initialTitle: "Token Usage"
        ) { _ in }
        #expect(!hostView.isUsingPureAppKitCenterFastPath)

        #expect(controller.embeddedToolDeck.closeTab(opened.id, confirmIfDirty: false))
        #expect(hostView.isUsingPureAppKitCenterFastPath)
        #expect(hostView.activeSplitTreeNSView?.cachedLeafCount == 2)
    }

    @Test func layoutDoesNotMutateSubviewsAndKeepsDividersAboveLeaves() throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let app = try #require(delegate.ghostty.app)
        let controller = TerminalController(delegate.ghostty, withSurfaceTree: .init())
        let window = try #require(controller.window)
        window.isReleasedWhenClosed = false
        window.setFrame(NSRect(x: 100, y: 100, width: 1200, height: 800), display: false)
        defer { controller.close() }

        let hostView = try #require(controller.workspaceHostView)
        let splitView = try #require(hostView.activeSplitTreeNSView)

        let surfaceA = Ghostty.SurfaceView(app)
        let surfaceB = Ghostty.SurfaceView(app)
        let surfaceC = Ghostty.SurfaceView(app)

        // Start with a 2-pane split (1 divider).
        var tree = SplitTree(view: surfaceA)
        tree = try tree.inserting(view: surfaceB, at: surfaceA, direction: .right)
        controller.surfaceTree = tree

        #expect(splitView.cachedLeafCount == 2)
        #expect(splitView.visibleDividerCount == 1)

        // Repeated window layout passes must never remove/re-add divider subviews.
        let subviewsBeforeLayout = splitView.subviews.map(ObjectIdentifier.init)
        window.layoutIfNeeded()
        splitView.needsLayout = true
        window.layoutIfNeeded()
        let subviewsAfterLayout = splitView.subviews.map(ObjectIdentifier.init)
        #expect(subviewsBeforeLayout == subviewsAfterLayout)

        // Adding a 3rd leaf when a divider already exists must keep all dividers
        // above all leaf hosting views in z-order.
        tree = try tree.inserting(view: surfaceC, at: surfaceB, direction: .down)
        controller.surfaceTree = tree

        #expect(splitView.cachedLeafCount == 3)
        #expect(splitView.visibleDividerCount == 2)
        #expect(splitView.subviews.count == 5)

        // Last 2 subviews must be the dividers (non-NSHostingView) above the 3 leaf hosts.
        let hostingCount = splitView.subviews.prefix(3).filter { $0 is NSView && !String(describing: type(of: $0)).contains("SplitDividerNSView") }.count
        let dividerCount = splitView.subviews.suffix(2).filter { String(describing: type(of: $0)).contains("SplitDividerNSView") }.count
        #expect(hostingCount == 3)
        #expect(dividerCount == 2)

        let subviewsBeforeThirdLayout = splitView.subviews.map(ObjectIdentifier.init)
        window.layoutIfNeeded()
        splitView.needsLayout = true
        window.layoutIfNeeded()
        #expect(splitView.subviews.map(ObjectIdentifier.init) == subviewsBeforeThirdLayout)

        // Zooming removes dividers outside of layout(); unzooming restores them cleanly.
        controller.surfaceTree = SplitTree(root: tree.root, zoomed: .leaf(view: surfaceB))
        #expect(splitView.cachedLeafCount == 1)
        #expect(splitView.visibleDividerCount == 0)
        window.layoutIfNeeded()

        controller.surfaceTree = tree
        #expect(splitView.cachedLeafCount == 3)
        #expect(splitView.visibleDividerCount == 2)
        window.layoutIfNeeded()
    }

    private func findFirstDescendant(
        in root: NSView,
        matching predicate: (NSView) -> Bool
    ) -> NSView? {
        if predicate(root) { return root }
        for subview in root.subviews {
            if let match = findFirstDescendant(in: subview, matching: predicate) {
                return match
            }
        }
        return nil
    }

    private func hitViewAtCenter(of slot: NSView, in window: NSWindow) -> NSView? {
        guard let contentView = window.contentView else { return nil }
        let centerInWindow = slot.convert(NSPoint(x: slot.bounds.midX, y: slot.bounds.midY), to: nil)
        return contentView.hitTest(contentView.convert(centerInWindow, from: nil))
    }

    private func settleMainQueueAndLayout(_ window: NSWindow, duration: Duration = .milliseconds(180)) async throws {
        window.layoutIfNeeded()
        try await Task.sleep(for: duration)
        window.layoutIfNeeded()
    }

    @Test func embeddedFilePreviewToolTabMountsContentAndRestoresSurfaceOnExit() async throws {
        let prevToolTabs = UserDefaults.standard.object(forKey: "Terminal.openToolPanelsInTabs")
        UserDefaults.standard.set(true, forKey: "Terminal.openToolPanelsInTabs")
        defer {
            if let prevToolTabs {
                UserDefaults.standard.set(prevToolTabs, forKey: "Terminal.openToolPanelsInTabs")
            } else {
                UserDefaults.standard.removeObject(forKey: "Terminal.openToolPanelsInTabs")
            }
        }

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        var cfg = Ghostty.SurfaceConfiguration()
        cfg.workingDirectory = "/tmp"
        let controller = TerminalController(delegate.ghostty, withBaseConfig: cfg)
        let window = try #require(controller.window)
        window.isReleasedWhenClosed = false
        window.setFrame(NSRect(x: 100, y: 100, width: 1200, height: 800), display: true)
        window.makeKeyAndOrderFront(nil)
        defer { controller.close() }

        let hostView = try #require(controller.workspaceHostView)
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controller, in: window)
        try await settleMainQueueAndLayout(window, duration: .milliseconds(250))

        let surface = try #require(controller.focusedSurface ?? controller.surfaceTree.first)
        let slot = hostView.centerWorkspaceSlot
        #expect(hostView.isUsingPureAppKitCenterFastPath)
        #expect(surface.window === window)
        #expect(hitViewAtCenter(of: slot, in: window) === surface)

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-embedded-preview-\(UUID().uuidString).txt")
        try "hello embedded preview\nsecond line\n".write(to: tmpFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let kind = try #require(FilePreviewKind.detect(for: tmpFile))
        #expect(EmbeddedToolTabManager.shared.openFilePreview(
            url: tmpFile,
            kind: kind,
            systemOpenKind: .auto,
            lineRange: nil,
            over: window
        ))
        try await settleMainQueueAndLayout(window)

        // Regression guard: `TerminalCenterCanvasRootView` must render
        // `EmbeddedToolTabSplitWorkspaceView` (with the tool editor mounted on top),
        // never falling back to a frozen occluded terminal canvas.
        #expect(!hostView.isUsingPureAppKitCenterFastPath)
        #expect(controller.isTerminalCoveredByToolTab)
        let editorView = findFirstDescendant(in: slot) {
            String(describing: type(of: $0)) == "WincEditorNSView"
        }
        #expect(editorView != nil)
        #expect((editorView?.bounds.width ?? 0) > 100)
        #expect((editorView?.bounds.height ?? 0) > 100)
        #expect(hitViewAtCenter(of: slot, in: window) === editorView)

        // Switching back to the Terminal tab while keeping the preview open must
        // uncover the surface and restore hit-testing and keyboard focus.
        controller.embeddedToolDeck.selectTerminal()
        try await settleMainQueueAndLayout(window)
        #expect(!controller.isTerminalCoveredByToolTab)
        #expect(surface.window === window)
        #expect(hitViewAtCenter(of: slot, in: window) === surface)
        #expect(window.firstResponder === surface)

        // Splitting the preview tab side-by-side must display both panes simultaneously.
        let tabID = try #require(controller.embeddedToolDeck.tabs.first?.id)
        #expect(controller.embeddedToolDeck.splitTab(tabID, direction: .right))
        try await settleMainQueueAndLayout(window)
        #expect(controller.embeddedToolDeck.isSplit)
        #expect(!controller.isTerminalCoveredByToolTab)
        let splitEditorView = findFirstDescendant(in: slot) {
            String(describing: type(of: $0)) == "WincEditorNSView"
        }
        #expect(splitEditorView != nil)
        #expect(surface.bounds.width > 100)
        #expect(surface.bounds.width < slot.bounds.width * 0.75)

        // Focus Terminal in the split, then close the unfocused side-by-side tool tab:
        // returning to pure AppKit fast path must preserve terminal focus and full bounds.
        controller.embeddedToolDeck.focusGroup(controller.embeddedToolDeck.terminalGroupID)
        try await settleMainQueueAndLayout(window)
        #expect(window.firstResponder === surface)

        #expect(controller.embeddedToolDeck.closeTab(tabID, confirmIfDirty: false))
        try await settleMainQueueAndLayout(window)
        #expect(hostView.isUsingPureAppKitCenterFastPath)
        #expect(!controller.isTerminalCoveredByToolTab)
        #expect(surface.window === window)
        #expect(abs(surface.bounds.width - slot.bounds.width) < 2)
        #expect(hitViewAtCenter(of: slot, in: window) === surface)
        #expect(window.firstResponder === surface)

        // Re-open covering Terminal and close directly while tool tab is focused.
        #expect(EmbeddedToolTabManager.shared.openFilePreview(
            url: tmpFile,
            kind: kind,
            systemOpenKind: .auto,
            lineRange: nil,
            over: window
        ))
        try await settleMainQueueAndLayout(window)
        let secondTabID = try #require(controller.embeddedToolDeck.tabs.first?.id)
        #expect(controller.embeddedToolDeck.closeTab(secondTabID, confirmIfDirty: false))
        try await settleMainQueueAndLayout(window)
        #expect(hostView.isUsingPureAppKitCenterFastPath)
        #expect(!controller.isTerminalCoveredByToolTab)
        #expect(surface.window === window)
        #expect(abs(surface.bounds.width - slot.bounds.width) < 2)
        #expect(hitViewAtCenter(of: slot, in: window) === surface)
        #expect(window.firstResponder === surface)
    }

    @Test func embeddedAgentSessionDetailToolTabMountsPaneAndRestoresSurfaceOnClose() async throws {
        let prevToolTabs = UserDefaults.standard.object(forKey: "Terminal.openToolPanelsInTabs")
        UserDefaults.standard.set(true, forKey: "Terminal.openToolPanelsInTabs")
        defer {
            if let prevToolTabs {
                UserDefaults.standard.set(prevToolTabs, forKey: "Terminal.openToolPanelsInTabs")
            } else {
                UserDefaults.standard.removeObject(forKey: "Terminal.openToolPanelsInTabs")
            }
        }

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        var cfg = Ghostty.SurfaceConfiguration()
        cfg.workingDirectory = "/tmp"
        let controller = TerminalController(delegate.ghostty, withBaseConfig: cfg)
        let window = try #require(controller.window)
        window.isReleasedWhenClosed = false
        window.setFrame(NSRect(x: 100, y: 100, width: 1200, height: 800), display: true)
        window.makeKeyAndOrderFront(nil)
        defer { controller.close() }

        let hostView = try #require(controller.workspaceHostView)
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controller, in: window)
        try await settleMainQueueAndLayout(window, duration: .milliseconds(250))

        let surface = try #require(controller.focusedSurface ?? controller.surfaceTree.first)
        let slot = hostView.centerWorkspaceSlot
        #expect(hostView.isUsingPureAppKitCenterFastPath)

        var snapshot = SessionSnapshot()
        snapshot.source = "claude"
        snapshot.providerSessionId = "embedded-tool-tab-test-\(UUID().uuidString)"
        snapshot.lastUserPrompt = "Verify embedded agent detail tab"
        let record = AgentSessionRecord(hookSession: snapshot, sessionId: snapshot.providerSessionId ?? "test")

        #expect(EmbeddedToolTabManager.shared.openAgentSessionDetail(
            EmbeddedAgentSessionPayload(
                record: record,
                workingDirectory: "/tmp",
                initialSearchQuery: "",
                initialSearchOptions: AgentSessionSearchOptions()
            ),
            over: window
        ))
        try await settleMainQueueAndLayout(window)

        #expect(!hostView.isUsingPureAppKitCenterFastPath)
        #expect(controller.isTerminalCoveredByToolTab)
        #expect(controller.embeddedToolDeck.activeTab?.kind == .agentSessionDetail)
        let anchorView = findFirstDescendant(in: slot) {
            String(describing: type(of: $0)).contains("EmbeddedPaneWindowFrameAnchor")
        }
        #expect(anchorView != nil)
        #expect((anchorView?.bounds.width ?? 0) > 100)
        // Center hit-test must land on the mounted Agent session detail view, not the occluded SurfaceView.
        #expect(hitViewAtCenter(of: slot, in: window) !== surface)

        let tabID = try #require(controller.embeddedToolDeck.activeTab?.id)
        #expect(controller.embeddedToolDeck.closeTab(tabID, confirmIfDirty: false))
        try await settleMainQueueAndLayout(window)

        #expect(hostView.isUsingPureAppKitCenterFastPath)
        #expect(!controller.isTerminalCoveredByToolTab)
        #expect(surface.window === window)
        #expect(abs(surface.bounds.width - slot.bounds.width) < 2)
        #expect(hitViewAtCenter(of: slot, in: window) === surface)
        #expect(window.firstResponder === surface)
    }

    private func ancestorChain(from view: NSView) -> [NSView] {
        var result: [NSView] = []
        var current = view.superview
        while let v = current {
            result.append(v)
            current = v.superview
        }
        return result
    }

    private func ioSurfacePurgeDiagnostic(_ surface: Ghostty.SurfaceView) -> String {
        guard let io = surface.layer?.contents as? IOSurface else {
            return "contents=\(String(describing: surface.layer?.contents))"
        }
        var st = IOSurfacePurgeabilityState(rawValue: 0)
        let kr = io.setPurgeable(.purgeableKeepCurrent, oldState: &st)
        return "kr=\(kr) state=\(st.rawValue) inUse=\(io.isInUse) isWindowVisible=\(surface.isWindowVisible)"
    }

    /// Returns true if the `IOSurface` contains at least two distinct pixel
    /// values (i.e., rendered terminal content rather than a uniform blank fill).
    private func ioSurfaceHasRenderedContent(_ surface: IOSurface) -> Bool {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }

        let width = surface.width
        let height = surface.height
        let bytesPerRow = surface.bytesPerRow
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return false }

        let base = surface.baseAddress.assumingMemoryBound(to: UInt32.self)
        let firstPixel = base[0]
        let stridePixels = bytesPerRow / 4
        let stepY = max(1, height / 64)
        let stepX = max(1, width / 64)
        for y in stride(from: 0, to: height, by: stepY) {
            let row = base.advanced(by: y * stridePixels)
            for x in stride(from: 0, to: width, by: stepX) where row[x] != firstPixel {
                return true
            }
        }
        return false
    }

    @Test func embeddedToolTabHidesScrollViewWithoutReparentingAndRecoversPurgedIOSurface() async throws {
        let prevToolTabs = UserDefaults.standard.object(forKey: "Terminal.openToolPanelsInTabs")
        UserDefaults.standard.set(true, forKey: "Terminal.openToolPanelsInTabs")
        defer {
            if let prevToolTabs {
                UserDefaults.standard.set(prevToolTabs, forKey: "Terminal.openToolPanelsInTabs")
            } else {
                UserDefaults.standard.removeObject(forKey: "Terminal.openToolPanelsInTabs")
            }
        }

        let delegate = try #require(NSApp.delegate as? AppDelegate)
        var cfg = Ghostty.SurfaceConfiguration()
        cfg.workingDirectory = "/tmp"
        cfg.command = "/bin/sh -c 'i=1; while [ $i -le 12 ]; do printf \"ADECK_RENDER_CHECK_LINE_%02d\\n\" $i; i=$((i+1)); done; sleep 8'"
        let controller = TerminalController(delegate.ghostty, withBaseConfig: cfg)
        let window = try #require(controller.window)
        window.isReleasedWhenClosed = false
        window.setFrame(NSRect(x: 100, y: 100, width: 1200, height: 800), display: true)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let hostView = try #require(controller.workspaceHostView)
        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controller, in: window)
        try await settleMainQueueAndLayout(window, duration: .milliseconds(450))

        let surface = try #require(controller.focusedSurface ?? controller.surfaceTree.first)
        let slot = hostView.centerWorkspaceSlot
        #expect(surface.window === window)
        #expect(!surface.hasPurgedOrMissingBackingSurface)

        // Open an embedded Agent Session Detail tool tab covering Terminal
        // (matching the top tool tab bar configuration where blank canvas occurred).
        var snapshot = SessionSnapshot()
        snapshot.source = "claude"
        snapshot.providerSessionId = "embedded-render-regression-\(UUID().uuidString)"
        snapshot.lastUserPrompt = "Verify zero _NSGraphicsView reparenting and IOSurface recovery"
        let record = AgentSessionRecord(hookSession: snapshot, sessionId: snapshot.providerSessionId ?? "test")

        #expect(EmbeddedToolTabManager.shared.openAgentSessionDetail(
            EmbeddedAgentSessionPayload(
                record: record,
                workingDirectory: "/tmp",
                initialSearchQuery: "",
                initialSearchOptions: AgentSessionSearchOptions()
            ),
            over: window
        ))
        try await settleMainQueueAndLayout(window, duration: .milliseconds(250))

        #expect(controller.isTerminalCoveredByToolTab)
        let coveredAncestors = ancestorChain(from: surface)
        let coveredSummary = coveredAncestors.map { "\(type(of: $0))(hidden=\($0.isHidden),alpha=\($0.alphaValue))" }.joined(separator: " -> ")
        #expect(
            !coveredAncestors.contains { String(describing: type(of: $0)).contains("_NSGraphicsView") },
            "Unexpected _NSGraphicsView ancestor while covered: \(coveredSummary)"
        )
        let scrollView = try #require(coveredAncestors.compactMap { $0 as? SurfaceScrollView }.first)
        #expect(scrollView.isHidden)
        let documentViewID = ObjectIdentifier(try #require(surface.superview))
        let scrollViewID = ObjectIdentifier(scrollView)

        // Explicitly clear the backing render target while covered (simulating
        // hard memory-pressure reclamation) and verify `hasPurgedOrMissingBackingSurface`.
        if let rawSurface = surface.surface {
            ghostty_surface_release_render_targets(rawSurface, true)
        }
        try await Task.sleep(for: .milliseconds(120))
        #expect(surface.hasPurgedOrMissingBackingSurface, "Expected cleared backing surface: \(ioSurfacePurgeDiagnostic(surface))")

        // Switch back to Terminal while keeping the tool tab open in the top bar.
        let toolTabID = try #require(controller.embeddedToolDeck.tabs.first?.id)
        controller.embeddedToolDeck.selectTerminal()
        try await settleMainQueueAndLayout(window, duration: .milliseconds(300))

        let restoredAncestors = ancestorChain(from: surface)
        #expect(!restoredAncestors.contains { String(describing: type(of: $0)).contains("_NSGraphicsView") })
        let restoredScrollView = try #require(restoredAncestors.compactMap { $0 as? SurfaceScrollView }.first)
        #expect(ObjectIdentifier(restoredScrollView) == scrollViewID)
        #expect(surface.superview.map(ObjectIdentifier.init) == documentViewID)
        #expect(!restoredScrollView.isHidden)
        #expect(!surface.isHidden)
        #expect(surface.alphaValue == 1)
        #expect(surface.layer?.isHidden == false)
        #expect(surface.layer?.opacity == 1)
        #expect(!surface.hasPurgedOrMissingBackingSurface)

        let restoredIO = try #require(surface.layer?.contents as? IOSurface)
        #expect(ioSurfaceHasRenderedContent(restoredIO))
        #expect(hitViewAtCenter(of: slot, in: window) === surface)
        #expect(window.firstResponder === surface)

        // Repeat same-bounds toggle combined with background tab occlusion
        // (`orderOut` drops WindowServer's `inUse` ref so the retained IOSurface
        // transitions to `kIOSurfacePurgeableEmpty` while `layer.contents != nil`).
        controller.embeddedToolDeck.selectTab(toolTabID)
        try await settleMainQueueAndLayout(window, duration: .milliseconds(200))
        #expect(restoredScrollView.isHidden)

        window.orderOut(nil)
        try await Task.sleep(for: .milliseconds(150))
        if let io = surface.layer?.contents as? IOSurface {
            _ = io.setPurgeable(.purgeableEmpty, oldState: nil)
        }
        #expect(surface.layer?.contents != nil)
        #expect(surface.hasPurgedOrMissingBackingSurface, "Expected purged-in-place IOSurface: \(ioSurfacePurgeDiagnostic(surface))")

        window.makeKeyAndOrderFront(nil)
        controller.embeddedToolDeck.selectTerminal()
        try await settleMainQueueAndLayout(window, duration: .milliseconds(300))
        #expect(!restoredScrollView.isHidden)
        #expect(!surface.hasPurgedOrMissingBackingSurface, "Expected recovered non-volatile IOSurface: \(ioSurfacePurgeDiagnostic(surface))")
        let secondRestoredIO = try #require(surface.layer?.contents as? IOSurface)
        #expect(ioSurfaceHasRenderedContent(secondRestoredIO))
        #expect(window.firstResponder === surface)
    }

    @Test func detachedSurfaceScrollViewDoesNotClobberAdoptedSurfaceFrame() throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let app = try #require(delegate.ghostty.app)
        let surface = Ghostty.SurfaceView(app)

        let oldScrollView = SurfaceScrollView(contentSize: CGSize(width: 400, height: 300), surfaceView: surface)
        let newScrollView = SurfaceScrollView(contentSize: CGSize(width: 800, height: 600), surfaceView: surface)

        newScrollView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        newScrollView.layoutSubtreeIfNeeded()
        #expect(surface.frame.size == CGSize(width: 800, height: 600))

        // Laying out the detached previous scroll view must not overwrite the
        // frame of the surface that has already been adopted by `newScrollView`.
        oldScrollView.frame = NSRect(x: 0, y: 0, width: 120, height: 90)
        oldScrollView.layoutSubtreeIfNeeded()
        #expect(surface.frame.size == CGSize(width: 800, height: 600))
        #expect(surface.superview !== oldScrollView)
    }

    @Test func surfaceViewBackingPropertiesGuardAgainstZeroFrameNaN() async throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        var cfg = Ghostty.SurfaceConfiguration()
        cfg.workingDirectory = "/tmp"
        cfg.command = "/bin/sh -c 'sleep 4'"
        let controller = TerminalController(delegate.ghostty, withBaseConfig: cfg)
        let window = try #require(controller.window)
        window.isReleasedWhenClosed = false
        window.setFrame(NSRect(x: 100, y: 100, width: 900, height: 600), display: true)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        TabGroupChromeCoordinatorRegistry.shared.activate(controller: controller, in: window)
        try await settleMainQueueAndLayout(window, duration: .milliseconds(250))

        let surface = try #require(controller.focusedSurface ?? controller.surfaceTree.first)
        let initialSize = try #require(surface.surfaceSize)
        #expect(initialSize.columns > 0)
        #expect(initialSize.rows > 0)

        let originalFrame = surface.frame
        surface.frame = .zero
        surface.viewDidChangeBackingProperties()
        surface.frame = originalFrame
        try await settleMainQueueAndLayout(window, duration: .milliseconds(120))

        let afterSize = try #require(surface.surfaceSize)
        #expect(afterSize.columns > 0)
        #expect(afterSize.rows > 0)
        #expect(surface.layer?.contentsScale == window.backingScaleFactor)
    }

    @Test func centerWorkspaceAndSplitTreeClipToBoundsAndDisableAutomaticScrollInsets() throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let app = try #require(delegate.ghostty.app)
        let controller = TerminalController(delegate.ghostty, withSurfaceTree: .init())
        let window = try #require(controller.window)
        window.isReleasedWhenClosed = false
        window.setFrame(NSRect(x: 100, y: 100, width: 1200, height: 800), display: false)
        defer { controller.close() }

        let hostView = try #require(controller.workspaceHostView)
        let splitView = try #require(hostView.activeSplitTreeNSView)
        #expect(hostView.centerWorkspaceSlot.clipsToBounds)
        #expect(splitView.clipsToBounds)

        let surfaceA = Ghostty.SurfaceView(app)
        let surfaceB = Ghostty.SurfaceView(app)
        var tree = SplitTree(view: surfaceA)
        tree = try tree.inserting(view: surfaceB, at: surfaceA, direction: .down)
        controller.surfaceTree = tree
        window.layoutIfNeeded()

        let surfaceScrollView = SurfaceScrollView(
            contentSize: CGSize(width: 600, height: 400),
            surfaceView: Ghostty.SurfaceView(app)
        )
        let innerScrollView = try #require(
            surfaceScrollView.subviews.first(where: { $0 is NSScrollView }) as? NSScrollView
        )
        #expect(!innerScrollView.automaticallyAdjustsContentInsets)
        #expect(innerScrollView.contentInsets.top == 0)
        #expect(innerScrollView.contentInsets.bottom == 0)
        #expect(innerScrollView.contentInsets.left == 0)
        #expect(innerScrollView.contentInsets.right == 0)
    }

    @Test func splitPaneVisualAgentSwitchesOnlyTargetPaneAndPrunesOnClose() throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let app = try #require(delegate.ghostty.app)
        let controller = TerminalController(delegate.ghostty, withSurfaceTree: .init())
        let window = try #require(controller.window)
        window.isReleasedWhenClosed = false
        window.setFrame(NSRect(x: 100, y: 100, width: 1200, height: 800), display: false)
        defer { controller.close() }

        let hostView = try #require(controller.workspaceHostView)
        let splitView = try #require(hostView.activeSplitTreeNSView)

        let surfaceA = Ghostty.SurfaceView(app)
        let surfaceB = Ghostty.SurfaceView(app)
        var tree = SplitTree(view: surfaceA)
        tree = try tree.inserting(view: surfaceB, at: surfaceA, direction: .right)
        controller.surfaceTree = tree
        controller.focusedSurface = surfaceA
        window.layoutIfNeeded()

        let recordA = AgentSessionRecord(
            id: "session-pane-a",
            source: AgentSessionRecord.source(forSessionSource: "claude"),
            title: "Pane A Agent",
            transcriptPath: "",
            lastModified: Date(),
            isRunning: true,
            liveSurfaceID: surfaceA.id.uuidString
        )
        let recordB = AgentSessionRecord(
            id: "session-pane-b",
            source: AgentSessionRecord.source(forSessionSource: "codex"),
            title: "Pane B Agent",
            transcriptPath: "",
            lastModified: Date(),
            isRunning: true,
            liveSurfaceID: surfaceB.id.uuidString
        )

        // Default (experimental flag disabled): falls back to full-tab visual presentation.
        controller.presentVisualAgentSession(
            record: recordA,
            workingDirectory: "/tmp",
            targetSurfaceID: surfaceA.id,
            experimentalSplitPaneEnabled: false
        )
        #expect(controller.visualAgentPresentation?.isSession == true)
        #expect(controller.paneVisualAgentSessions.isEmpty)
        controller.showTerminalCanvas(focusing: surfaceA)
        #expect(controller.visualAgentPresentation == nil)

        // Enabled: only target split pane A switches while sibling pane B stays live.
        controller.presentVisualAgentSession(
            record: recordA,
            workingDirectory: "/tmp",
            targetSurfaceID: surfaceA.id,
            experimentalSplitPaneEnabled: true
        )
        window.layoutIfNeeded()

        #expect(controller.visualAgentPresentation == nil)
        #expect(!hostView.isShowingVisualAgentCanvas)
        #expect(controller.isPaneShowingVisualAgent(surfaceA.id))
        #expect(!controller.isPaneShowingVisualAgent(surfaceB.id))
        #expect(splitView.renderedVisualSessionSurfaceIDs == [surfaceA.id])
        #expect(splitView.renderedLastFocusedSurfaceID == surfaceA.id)
        #expect(controller.isShowingVisualSession(forSurfaceID: surfaceA.id))
        #expect(!controller.isShowingVisualSession(forSurfaceID: surfaceB.id))
        #expect(controller.visualAgentTitlebarToggleMode == .canSwitchToTerminal)
        #expect(splitView.cachedLeafCount == 2)
        #expect(splitView.visibleDividerCount == 1)

        // Both split panes can independently show visual views simultaneously,
        // and the leaf host renders the new session synchronously without waiting
        // for a sibling focus event (guards against Combine `@Published` willSet lag).
        controller.presentVisualAgentSession(
            record: recordB,
            workingDirectory: "/tmp",
            targetSurfaceID: surfaceB.id,
            experimentalSplitPaneEnabled: true
        )
        window.layoutIfNeeded()
        #expect(controller.isPaneShowingVisualAgent(surfaceA.id))
        #expect(controller.isPaneShowingVisualAgent(surfaceB.id))
        #expect(splitView.renderedVisualSessionSurfaceIDs == [surfaceA.id, surfaceB.id])
        #expect(controller.focusedSurface === surfaceB)
        #expect(splitView.renderedLastFocusedSurfaceID == surfaceB.id)

        // Dismissing pane A synchronously removes its visual overlay and leaves pane B intact.
        controller.dismissPaneVisualAgentSession(forSurfaceID: surfaceA.id, focusTerminal: false)
        #expect(!controller.isPaneShowingVisualAgent(surfaceA.id))
        #expect(controller.isPaneShowingVisualAgent(surfaceB.id))
        #expect(splitView.renderedVisualSessionSurfaceIDs == [surfaceB.id])

        // Closing pane B from the split tree prunes its visual session automatically.
        controller.surfaceTree = SplitTree(view: surfaceA)
        #expect(controller.paneVisualAgentSessions.isEmpty)
        #expect(splitView.renderedVisualSessionSurfaceIDs.isEmpty)
    }

    @Test func splitPaneFocusSyncsAcrossVisualDismissAndKeyboardNavigation() throws {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        let app = try #require(delegate.ghostty.app)
        let controller = TerminalController(delegate.ghostty, withSurfaceTree: .init())
        let window = try #require(controller.window)
        window.isReleasedWhenClosed = false
        window.setFrame(NSRect(x: 100, y: 100, width: 1200, height: 800), display: false)
        defer { controller.close() }

        let hostView = try #require(controller.workspaceHostView)
        let splitView = try #require(hostView.activeSplitTreeNSView)

        let surfaceA = Ghostty.SurfaceView(app)
        let surfaceB = Ghostty.SurfaceView(app)
        var tree = SplitTree(view: surfaceA)
        tree = try tree.inserting(view: surfaceB, at: surfaceA, direction: .down)
        controller.surfaceTree = tree
        controller.focusedSurfaceDidChange(to: surfaceA)
        window.layoutIfNeeded()

        let recordB = AgentSessionRecord(
            id: "session-focus-pane-b",
            source: AgentSessionRecord.source(forSessionSource: "claude"),
            title: "Pane B Focus",
            transcriptPath: "",
            lastModified: Date(),
            isRunning: true,
            liveSurfaceID: surfaceB.id.uuidString
        )

        // Switching unfocused pane B into Visual Agent focuses pane B and syncs leaf hosts.
        controller.presentVisualAgentSession(
            record: recordB,
            workingDirectory: "/tmp",
            targetSurfaceID: surfaceB.id,
            experimentalSplitPaneEnabled: true
        )
        #expect(controller.focusedSurface === surfaceB)
        #expect(splitView.renderedLastFocusedSurfaceID == surfaceB.id)
        #expect(splitView.renderedVisualSessionSurfaceIDs == [surfaceB.id])

        // Keyboard split navigation to terminal pane A updates controller + split leaf focus.
        controller.focusSplitTarget(surfaceA, from: surfaceB)
        #expect(controller.focusedSurface === surfaceA)
        #expect(splitView.renderedLastFocusedSurfaceID == surfaceA.id)

        // Keyboard split navigation back into Visual Agent pane B updates focus
        // without handing firstResponder to the hidden backing terminal surface.
        controller.focusSplitTarget(surfaceB, from: surfaceA)
        #expect(controller.focusedSurface === surfaceB)
        #expect(splitView.renderedLastFocusedSurfaceID == surfaceB.id)
        #expect(window.firstResponder !== surfaceB)

        // Returning pane B to Terminal while pane A was focused immediately clears
        // its overlay and moves focus back to pane B.
        controller.focusSplitTarget(surfaceA, from: surfaceB)
        #expect(controller.focusedSurface === surfaceA)
        controller.dismissPaneVisualAgentSession(forSurfaceID: surfaceB.id, focusTerminal: true)
        #expect(splitView.renderedVisualSessionSurfaceIDs.isEmpty)
        #expect(controller.focusedSurface === surfaceB)
        #expect(splitView.renderedLastFocusedSurfaceID == surfaceB.id)
    }
}
