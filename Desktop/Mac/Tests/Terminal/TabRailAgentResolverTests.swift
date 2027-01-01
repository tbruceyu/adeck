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
        // 2. Unseen completion / BEL beats working
        #expect(
            TabRailVisualStatus.resolve(
                hasAgentAttention: false,
                hasBell: false,
                hasUnseenAgentCompletion: true,
                executionStatus: .working,
                residencyState: .live,
                tabColor: .none
            ) == .unseenOrBell
        )
        #expect(
            TabRailVisualStatus.resolve(
                hasAgentAttention: false,
                hasBell: true,
                hasUnseenAgentCompletion: false,
                executionStatus: nil,
                residencyState: .live,
                tabColor: .none
            ) == .unseenOrBell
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

    @Test func appKitRowAndCompactTileRenderScheme1IconsAndStatuses() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 60),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        // 1. Plain idle terminal row -> wireframe icon, no orbital ring, no corner dot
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
            agentSource: nil
        )
        let rowCell = VerticalTabRowCellView(identifier: NSUserInterfaceItemIdentifier("TestRow"))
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
        #expect(rowCell.identityBadgeForTesting.agentSource == nil)
        #expect(rowCell.identityBadgeForTesting.visualStatus == .idle)
        #expect(!rowCell.identityBadgeForTesting.isShowingOrbitalRingForTesting)
        #expect(!rowCell.identityBadgeForTesting.isShowingCornerDotForTesting)
        #expect(rowCell.identityBadgeForTesting.displayedImageForTesting != nil)

        // 2. Hook-free working Claude tab via OSC braille prefix -> orbital ring ON, title stripped of "⠂ "
        let oscWorkingClaude = WindowTabsModel.Tab(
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
            agentSource: "claude"
        )
        rowCell.configure(
            tab: oscWorkingClaude,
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
        #expect(rowCell.identityBadgeForTesting.agentSource == "claude")
        #expect(rowCell.identityBadgeForTesting.visualStatus == .working)
        #expect(rowCell.identityBadgeForTesting.isShowingOrbitalRingForTesting)
        #expect(!rowCell.identityBadgeForTesting.isShowingCornerDotForTesting)
        #expect(rowCell.titleAttributedStringForTesting.string == "Fix sidebar layout")

        // 3. Hibernated Cursor tab preserves its brand source AND shows moon corner symbol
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
            agentSource: "cursor"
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
        #expect(rowCell.identityBadgeForTesting.agentSource == "cursor")
        #expect(rowCell.identityBadgeForTesting.visualStatus == .hibernated)
        #expect(rowCell.identityBadgeForTesting.isShowingCornerSymbolForTesting)

        // 4. Compact tile renders Agent brand icon and orbital ring when working
        let compactCell = VerticalCompactTabCellView(identifier: NSUserInterfaceItemIdentifier("TestCompact"))
        compactCell.configure(
            tab: oscWorkingClaude,
            groupColor: .systemTeal,
            shortcutHint: nil,
            isSubGroup: false,
            isSelected: true,
            isHovered: false,
            topGap: 0,
            bottomGap: 0
        )
        #expect(compactCell.identityBadgeForTesting.agentSource == "claude")
        #expect(compactCell.identityBadgeForTesting.visualStatus == .working)
        #expect(compactCell.identityBadgeForTesting.isShowingOrbitalRingForTesting)
        #expect(compactCell.identityBadgeForTesting.displayedImageForTesting != nil)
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
