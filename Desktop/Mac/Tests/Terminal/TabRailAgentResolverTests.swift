import AdeckHUD
import AppKit
import Foundation
import Testing
@testable import Adeck

@Suite(.serialized)
@MainActor
struct TabRailAgentResolverTests {
    @Test func processIdentitiesResolveNativeAndRuntimeWrappedAgentsWithoutHooks() {
        let nativeCases: [(path: String, args: [String], expected: String)] = [
            ("/Users/dev/.local/bin/claude", ["claude"], "claude"),
            ("/opt/homebrew/bin/codex", ["codex"], "codex"),
            ("/usr/local/bin/agy", ["agy", "--resume", "abc"], "antigravity"),
            ("/Users/dev/.local/share/cursor-agent/versions/1.0/cursor-agent", ["cursor-agent"], "cursor"),
            ("/usr/local/bin/traex", ["traex"], "trae"),
            ("/opt/homebrew/bin/opencode", ["opencode"], "opencode"),
            ("/opt/homebrew/bin/gemini", ["gemini"], "gemini"),
        ]
        for item in nativeCases {
            let identity = Ghostty.Surface.ProcessIdentity(
                pid: 4201,
                executablePath: item.path,
                arguments: item.args
            )
            #expect(TabRailAgentResolver.resolveAgentSource(fromProcessIdentities: [identity]) == item.expected)
        }

        // Runtime-wrapped Node / Python CLIs detected via KERN_PROCARGS2 argv.
        let nodeGemini = Ghostty.Surface.ProcessIdentity(
            pid: 4202,
            executablePath: "/opt/homebrew/bin/node",
            arguments: ["node", "/opt/homebrew/lib/node_modules/@google/gemini-cli/dist/index.js"]
        )
        #expect(TabRailAgentResolver.resolveAgentSource(fromProcessIdentities: [nodeGemini]) == "gemini")

        let nodeCodex = Ghostty.Surface.ProcessIdentity(
            pid: 4203,
            executablePath: "/opt/homebrew/bin/node",
            arguments: ["node", "/usr/local/lib/node_modules/@openai/codex/bin/codex.js"]
        )
        #expect(TabRailAgentResolver.resolveAgentSource(fromProcessIdentities: [nodeCodex]) == "codex")

        // Plain interactive shells, SSH, and background app-server daemons must remain Terminal (`nil`).
        let nonAgentIdentities: [Ghostty.Surface.ProcessIdentity] = [
            .init(pid: 4210, executablePath: "/bin/zsh", arguments: ["-zsh"]),
            .init(pid: 4211, executablePath: "/usr/bin/ssh", arguments: ["ssh", "dev@example.test"]),
            .init(
                pid: 4212,
                executablePath: "/opt/homebrew/bin/codex",
                arguments: ["codex", "app-server", "--managed-daemon"]
            ),
            .init(
                pid: 4213,
                executablePath: "/usr/local/bin/traex",
                arguments: ["traex", "app-server"]
            ),
        ]
        for identity in nonAgentIdentities {
            #expect(TabRailAgentResolver.resolveAgentSource(fromProcessIdentities: [identity]) == nil)
        }
    }

    @Test func remoteTitleFallbackIsConservativeWhenHooksAreDisabled() {
        #expect(TabRailAgentResolver.inferredAgentSource(fromRemoteTitle: "dev@prod:✳ Claude Code") == "claude")
        #expect(TabRailAgentResolver.inferredAgentSource(fromRemoteTitle: "dev@prod:Cursor Agent (feat)") == "cursor")
        #expect(TabRailAgentResolver.inferredAgentSource(fromRemoteTitle: "dev@prod:◐ Codex") == "codex")
        // Paths or generic commands must not false-positive as an Agent brand.
        #expect(TabRailAgentResolver.inferredAgentSource(fromRemoteTitle: "dev@prod:~/Projects/codex-docs") == nil)
        #expect(TabRailAgentResolver.inferredAgentSource(fromRemoteTitle: "dev@prod:journalctl -fu adeck") == nil)
    }

    @Test func nativeOscStatusInferenceAndRailTitleDeduplicationWorkWithoutHooks() {
        // Claude braille spinner -> .working; settled asterisk -> nil
        #expect(TabRailAgentResolver.inferredNativeExecutionStatus(from: "⠂ Refactor sidebar") == .working)
        #expect(TabRailAgentResolver.inferredNativeExecutionStatus(from: "✳ Refactor sidebar") == nil)
        #expect(TabRailAgentResolver.railRowDisplayTitle("⠂ Refactor sidebar") == "Refactor sidebar")
        #expect(TabRailAgentResolver.railRowDisplayTitle("✳ Refactor sidebar") == "Refactor sidebar")

        // Codex quarter-circle & waiting dot
        #expect(TabRailAgentResolver.inferredNativeExecutionStatus(from: "◐ Fix WebRTC") == .working)
        #expect(TabRailAgentResolver.inferredNativeExecutionStatus(from: "● Confirm tool") == .waiting)
        #expect(TabRailAgentResolver.railRowDisplayTitle("◐ Fix WebRTC") == "Fix WebRTC")
        #expect(TabRailAgentResolver.railRowDisplayTitle("● Confirm tool") == "Confirm tool")

        // Cursor trailing native status suffixes
        #expect(TabRailAgentResolver.inferredNativeExecutionStatus(from: "API Audit - ⏳ Working ..·") == .working)
        #expect(TabRailAgentResolver.inferredNativeExecutionStatus(from: "API Audit - 🔐 Waiting for confirmation") == .waiting)
        #expect(TabRailAgentResolver.inferredNativeExecutionStatus(from: "API Audit - ✅ Ready") == nil)
        #expect(TabRailAgentResolver.railRowDisplayTitle("API Audit - ⏳ Working ..·") == "API Audit")
        #expect(TabRailAgentResolver.railRowDisplayTitle("API Audit - ✅ Ready") == "API Audit")

        // Ordinary titles and path prefixes must never be stripped.
        #expect(TabRailAgentResolver.railRowDisplayTitle("~/Projects/adeck") == "~/Projects/adeck")
        #expect(TabRailAgentResolver.railRowDisplayTitle("* build-release") == "* build-release")
        #expect(TabRailAgentResolver.railRowDisplayTitle("- notes") == "- notes")
    }

    @Test func visualStatusPriorityIsMutuallyExclusive() {
        // 1. Attention beats everything
        #expect(
            TabRailVisualStatus.resolve(
                hasAgentAttention: true,
                hasBell: true,
                hasUnseenAgentCompletion: true,
                executionStatus: .working,
                residencyState: .live,
                tabColor: .blue
            ) == .attention
        )
        // 2. Unseen normal Agent completion beats BEL and working (green corner dot)
        #expect(
            TabRailVisualStatus.resolve(
                hasAgentAttention: false,
                hasBell: true,
                hasUnseenAgentCompletion: true,
                executionStatus: .working,
                residencyState: .live,
                tabColor: .none
            ) == .completed
        )
        #expect(
            TabRailVisualStatus.resolve(
                hasAgentAttention: false,
                hasBell: false,
                hasUnseenAgentCompletion: true,
                executionStatus: nil,
                residencyState: .live,
                tabColor: .none
            ) == .completed
        )
        // 3. Plain terminal BEL (yellow/amber corner dot) beats working
        #expect(
            TabRailVisualStatus.resolve(
                hasAgentAttention: false,
                hasBell: true,
                hasUnseenAgentCompletion: false,
                executionStatus: nil,
                residencyState: .live,
                tabColor: .none
            ) == .bell
        )
        // 3. Working drives orbital ring
        #expect(
            TabRailVisualStatus.resolve(
                hasAgentAttention: false,
                hasBell: false,
                hasUnseenAgentCompletion: false,
                executionStatus: .working,
                residencyState: .live,
                tabColor: .none
            ) == .working
        )
        // 4. Hibernated and restoredDeferred
        #expect(
            TabRailVisualStatus.resolve(
                hasAgentAttention: false,
                hasBell: false,
                hasUnseenAgentCompletion: false,
                executionStatus: nil,
                residencyState: .hibernated,
                tabColor: .none
            ) == .hibernated
        )
        #expect(
            TabRailVisualStatus.resolve(
                hasAgentAttention: false,
                hasBell: false,
                hasUnseenAgentCompletion: false,
                executionStatus: nil,
                residencyState: .restoredDeferred,
                tabColor: .none
            ) == .restoredDeferred
        )
        // 5. Idle terminal with no tab color
        #expect(
            TabRailVisualStatus.resolve(
                hasAgentAttention: false,
                hasBell: false,
                hasUnseenAgentCompletion: false,
                executionStatus: nil,
                residencyState: .live,
                tabColor: .none
            ) == .idle
        )
    }

    @Test func persistedSurfaceMetadataRetainsResumeAgentID() throws {
        let surfaceID = UUID()
        let json = """
        {
          "focusedSurface": "\(surfaceID.uuidString)",
          "surfaceTree": {
            "version": 1,
            "root": {
              "view": {
                "uuid": "\(surfaceID.uuidString)",
                "pwd": "/tmp/workspace",
                "title": "Refactor sidebar",
                "resumeAgentID": "claude",
                "resumeSessionID": "sess-123"
              }
            }
          }
        }
        """
        let state = try JSONDecoder().decode(SessionPersistence.PersistedTabState.self, from: Data(json.utf8))
        #expect(state.surfaceMetadata.count == 1)
        #expect(state.surfaceMetadata[0].resumeAgentID == "claude")
    }

    @Test func appKitRowAndCompactTileRenderSurfaceModeStampAndUnderIconWorkingDots() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 60),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let rowCell = VerticalTabRowCellView(identifier: NSUserInterfaceItemIdentifier("TestRow"))
        rowCell.frame = NSRect(x: 0, y: 0, width: 240, height: 25)

        // 1. Plain idle terminal row -> wireframe icon, no >_ stamp, no working dots, no corner dot
        let terminalTab = WindowTabsModel.Tab(
            id: ObjectIdentifier(window),
            title: "~/Projects/adeck",
            surfaceTitles: [],
            isSelected: false,
            hasBell: false,
            hasAgentAttention: false,
            tabColor: .none,
            window: window,
            pwd: "/tmp/adeck",
            agentSource: nil,
            isVisualAgent: false
        )
        rowCell.configure(
            tab: terminalTab,
            groupColor: nil,
            shortcutHint: nil,
            isIndented: true,
            isSubGroup: false,
            isSelected: false,
            isHovered: false,
            insets: .init(),
            spinnerFrameIndex: 0,
            onClose: {}
        )
        rowCell.layoutSubtreeIfNeeded()
        #expect(rowCell.identityBadgeForTesting.agentSource == nil)
        #expect(!rowCell.identityBadgeForTesting.isVisualAgent)
        #expect(rowCell.identityBadgeForTesting.visualStatus == .idle)
        #expect(!rowCell.identityBadgeForTesting.isShowingTerminalStampForTesting)
        #expect(!rowCell.identityBadgeForTesting.isShowingWorkingDotsForTesting)
        #expect(!rowCell.identityBadgeForTesting.isShowingCornerDotForTesting)
        #expect(rowCell.identityBadgeForTesting.displayedImageForTesting != nil)

        // 2. Terminal-mode working Claude tab via OSC braille prefix ->
        //    bottom-right >_ stamp ON, 3 whisper dots directly BELOW icon, title stripped of "⠂ "
        let terminalWorkingClaude = WindowTabsModel.Tab(
            id: ObjectIdentifier(window),
            title: "⠂ Fix sidebar layout",
            surfaceTitles: [],
            isSelected: true,
            hasBell: false,
            hasAgentAttention: false,
            tabColor: .none,
            window: window,
            pwd: "/tmp/adeck",
            agentExecutionStatus: nil,
            agentSource: "claude",
            isVisualAgent: false
        )
        rowCell.configure(
            tab: terminalWorkingClaude,
            groupColor: nil,
            shortcutHint: nil,
            isIndented: true,
            isSubGroup: false,
            isSelected: true,
            isHovered: false,
            insets: .init(),
            spinnerFrameIndex: 0,
            onClose: {}
        )
        rowCell.layoutSubtreeIfNeeded()
        let badge = rowCell.identityBadgeForTesting
        #expect(badge.agentSource == "claude")
        #expect(!badge.isVisualAgent)
        #expect(badge.visualStatus == .working)
        #expect(badge.isShowingTerminalStampForTesting)
        #expect(badge.isShowingWorkingDotsForTesting)
        #expect(!badge.isShowingCornerDotForTesting)
        #expect(badge.terminalStampFrameForTesting.midX > badge.iconFrameForTesting.midX)
        #expect(badge.workingDotsFrameForTesting.minY >= badge.iconFrameForTesting.maxY)
        #expect(!badge.terminalStampFrameForTesting.intersects(badge.workingDotsFrameForTesting))
        #expect(rowCell.titleAttributedStringForTesting.string == "Fix sidebar layout")

        // 3. Visual-mode working Claude tab -> pure brand icon (NO >_ stamp) + 3 dots below icon
        let visualWorkingClaude = WindowTabsModel.Tab(
            id: ObjectIdentifier(window),
            title: "Design overflow sheet",
            surfaceTitles: [],
            isSelected: true,
            hasBell: false,
            hasAgentAttention: false,
            tabColor: .none,
            window: window,
            pwd: "/tmp/adeck",
            agentExecutionStatus: .working,
            agentSource: "claude",
            isVisualAgent: true
        )
        rowCell.configure(
            tab: visualWorkingClaude,
            groupColor: nil,
            shortcutHint: nil,
            isIndented: true,
            isSubGroup: false,
            isSelected: true,
            isHovered: false,
            insets: .init(),
            spinnerFrameIndex: 0,
            onClose: {}
        )
        rowCell.layoutSubtreeIfNeeded()
        #expect(badge.agentSource == "claude")
        #expect(badge.isVisualAgent)
        #expect(badge.visualStatus == .working)
        #expect(!badge.isShowingTerminalStampForTesting)
        #expect(badge.isShowingWorkingDotsForTesting)
        #expect(badge.workingDotsFrameForTesting.minY >= badge.iconFrameForTesting.maxY)

        // 4. Terminal-mode Attention Claude -> bottom-LEFT red dot + bottom-RIGHT >_ stamp (zero overlap)
        let terminalAttentionClaude = WindowTabsModel.Tab(
            id: ObjectIdentifier(window),
            title: "Approve shell command",
            surfaceTitles: [],
            isSelected: false,
            hasBell: false,
            hasAgentAttention: true,
            tabColor: .none,
            window: window,
            pwd: "/tmp/adeck",
            agentExecutionStatus: .waiting,
            agentSource: "claude",
            isVisualAgent: false
        )
        rowCell.configure(
            tab: terminalAttentionClaude,
            groupColor: nil,
            shortcutHint: nil,
            isIndented: true,
            isSubGroup: false,
            isSelected: false,
            isHovered: false,
            insets: .init(),
            spinnerFrameIndex: 0,
            onClose: {}
        )
        rowCell.layoutSubtreeIfNeeded()
        #expect(badge.visualStatus == .attention)
        #expect(badge.isShowingTerminalStampForTesting)
        #expect(badge.isShowingCornerDotForTesting)
        #expect(!badge.isShowingWorkingDotsForTesting)
        #expect(badge.cornerDotFrameForTesting.midX < badge.iconFrameForTesting.midX)
        #expect(badge.terminalStampFrameForTesting.midX > badge.iconFrameForTesting.midX)
        #expect(!badge.cornerDotFrameForTesting.intersects(badge.terminalStampFrameForTesting))

        // 4b. Unseen normal Agent completion renders a bottom-left GREEN dot;
        //     plain terminal BEL renders a bottom-left YELLOW dot.
        let completedVisualAgent = WindowTabsModel.Tab(
            id: ObjectIdentifier(window),
            title: "Finished refactoring",
            surfaceTitles: [],
            isSelected: false,
            hasBell: true,
            hasAgentAttention: false,
            tabColor: .none,
            window: window,
            pwd: "/tmp/adeck",
            hasUnseenAgentCompletion: true,
            agentSource: "antigravity",
            isVisualAgent: true
        )
        rowCell.configure(
            tab: completedVisualAgent,
            groupColor: nil,
            shortcutHint: nil,
            isIndented: true,
            isSubGroup: false,
            isSelected: false,
            isHovered: false,
            insets: .init(),
            spinnerFrameIndex: 0,
            onClose: {}
        )
        rowCell.layoutSubtreeIfNeeded()
        #expect(badge.visualStatus == .completed)
        #expect(badge.isShowingCornerDotForTesting)
        #expect(!badge.isShowingWorkingDotsForTesting)
        var expectedGreen: CGColor?
        badge.effectiveAppearance.performAsCurrentDrawingAppearance {
            expectedGreen = TabRailAdaptiveColor.runningGreenNSColor.cgColor
        }
        #expect(badge.cornerDotBackgroundColorForTesting == expectedGreen)

        let bellTerminal = WindowTabsModel.Tab(
            id: ObjectIdentifier(window),
            title: "xcodebuild test",
            surfaceTitles: [],
            isSelected: false,
            hasBell: true,
            hasAgentAttention: false,
            tabColor: .none,
            window: window,
            pwd: "/tmp/adeck",
            hasUnseenAgentCompletion: false,
            agentSource: nil,
            isVisualAgent: false
        )
        rowCell.configure(
            tab: bellTerminal,
            groupColor: nil,
            shortcutHint: nil,
            isIndented: true,
            isSubGroup: false,
            isSelected: false,
            isHovered: false,
            insets: .init(),
            spinnerFrameIndex: 0,
            onClose: {}
        )
        rowCell.layoutSubtreeIfNeeded()
        #expect(badge.visualStatus == .bell)
        #expect(badge.isShowingCornerDotForTesting)
        var expectedYellow: CGColor?
        badge.effectiveAppearance.performAsCurrentDrawingAppearance {
            expectedYellow = TabRailAdaptiveColor.bellNSColor.cgColor
        }
        #expect(badge.cornerDotBackgroundColorForTesting == expectedYellow)

        // 5. Hibernated Terminal-mode Cursor tab preserves brand + >_ stamp AND bottom-left moon symbol
        let hibernatedCursor = WindowTabsModel.Tab(
            id: ObjectIdentifier(window),
            title: "Migrate tokens",
            surfaceTitles: [],
            isSelected: false,
            hasBell: false,
            hasAgentAttention: false,
            tabColor: .none,
            window: window,
            pwd: "/tmp/adeck",
            isHibernated: true,
            agentSource: "cursor",
            isVisualAgent: false
        )
        rowCell.configure(
            tab: hibernatedCursor,
            groupColor: nil,
            shortcutHint: nil,
            isIndented: true,
            isSubGroup: false,
            isSelected: false,
            isHovered: false,
            insets: .init(),
            spinnerFrameIndex: 0,
            onClose: {}
        )
        rowCell.layoutSubtreeIfNeeded()
        #expect(badge.agentSource == "cursor")
        #expect(badge.visualStatus == .hibernated)
        #expect(badge.isShowingTerminalStampForTesting)
        #expect(badge.isShowingCornerSymbolForTesting)

        // 6. Compact tile renders >_ stamp for Terminal-mode and hides it for Visual-mode,
        //    with under-icon 3 working dots when running
        let compactCell = VerticalCompactTabCellView(identifier: NSUserInterfaceItemIdentifier("TestCompact"))
        compactCell.frame = NSRect(x: 0, y: 0, width: 54, height: 32)
        compactCell.configure(
            tab: terminalWorkingClaude,
            groupColor: .systemTeal,
            shortcutHint: nil,
            isSubGroup: false,
            isSelected: true,
            isHovered: false,
            topGap: 0,
            bottomGap: 0
        )
        compactCell.layoutSubtreeIfNeeded()
        #expect(compactCell.identityBadgeForTesting.agentSource == "claude")
        #expect(compactCell.identityBadgeForTesting.visualStatus == .working)
        #expect(compactCell.identityBadgeForTesting.isShowingTerminalStampForTesting)
        #expect(compactCell.identityBadgeForTesting.isShowingWorkingDotsForTesting)
        #expect(compactCell.identityBadgeForTesting.displayedImageForTesting != nil)

        compactCell.configure(
            tab: visualWorkingClaude,
            groupColor: .systemTeal,
            shortcutHint: nil,
            isSubGroup: false,
            isSelected: true,
            isHovered: false,
            topGap: 0,
            bottomGap: 0
        )
        compactCell.layoutSubtreeIfNeeded()
        #expect(!compactCell.identityBadgeForTesting.isShowingTerminalStampForTesting)
        #expect(compactCell.identityBadgeForTesting.isShowingWorkingDotsForTesting)
    }

    @Test func agentBrandIconImageRendersAllMajorBrandsInLightAndDarkModes() {
        AgentBrandIconImage.clearCache()
        let brands = ["claude", "codex", "antigravity", "gemini", "cursor", "trae", "opencode", "windsurf", "amp"]
        for brand in brands {
            for isDark in [false, true] {
                let image = AgentBrandIconImage.nsImage(for: brand, pointSize: 14, isDark: isDark)
                #expect(image.size.width == 14)
                #expect(image.size.height == 14)
            }
        }
        let terminalImage = AgentBrandIconImage.terminalWireframeImage(pointSize: 12)
        #expect(terminalImage.size.width > 0)
    }
}
