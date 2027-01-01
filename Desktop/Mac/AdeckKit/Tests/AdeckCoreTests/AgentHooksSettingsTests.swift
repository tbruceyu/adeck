import XCTest
import AdeckCore
@testable import AdeckHUD

@MainActor
final class AgentHooksSettingsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "AgentHooksSettingsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testDefaultsToDisabledAndOnboardingIncomplete() {
        XCTAssertFalse(AgentHooksSettings.isEnabled(defaults: defaults))
        XCTAssertFalse(AgentHooksSettings.hasCompletedOnboarding(defaults: defaults))

        let settings = AgentHooksSettings(defaults: defaults)
        XCTAssertFalse(settings.isEnabled)
        XCTAssertFalse(settings.hasCompletedOnboarding)
    }

    func testShouldPresentOnboardingOnLaunchRespectsStateAndEnvironment() {
        XCTAssertTrue(
            AgentHooksSettings.shouldPresentOnboardingOnLaunch(
                defaults: defaults,
                environment: [:]
            )
        )
        XCTAssertFalse(
            AgentHooksSettings.shouldPresentOnboardingOnLaunch(
                defaults: defaults,
                environment: ["ADECK_SKIP_HOOK_ONBOARDING": "1"]
            )
        )
        XCTAssertFalse(
            AgentHooksSettings.shouldPresentOnboardingOnLaunch(
                defaults: defaults,
                environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]
            )
        )

        let settings = AgentHooksSettings(defaults: defaults)
        settings.markOnboardingCompleted()
        XCTAssertFalse(
            AgentHooksSettings.shouldPresentOnboardingOnLaunch(
                defaults: defaults,
                environment: [:]
            )
        )

        settings.hasCompletedOnboarding = false
        settings.isEnabled = true
        XCTAssertFalse(
            AgentHooksSettings.shouldPresentOnboardingOnLaunch(
                defaults: defaults,
                environment: [:]
            )
        )
    }

    func testEnablingHooksPersistsAndPostsNotification() {
        let settings = AgentHooksSettings(defaults: defaults)
        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: AgentHooksSettings.didChangeNotification,
            object: settings,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        settings.isEnabled = true
        XCTAssertTrue(AgentHooksSettings.isEnabled(defaults: defaults))
        XCTAssertEqual(notificationCount, 1)

        settings.isEnabled = true
        XCTAssertEqual(notificationCount, 1, "Idempotent writes must not re-fire notifications")

        settings.isEnabled = false
        XCTAssertFalse(AgentHooksSettings.isEnabled(defaults: defaults))
        XCTAssertEqual(notificationCount, 2)

        let reloaded = AgentHooksSettings(defaults: defaults)
        XCTAssertFalse(reloaded.isEnabled)
    }

    func testProgramStatusIsDroppedWhenLocalHooksAreDisabled() {
        let state = AppState()
        var hooksEnabled = false
        state.isLocalAgentHooksEnabled = { hooksEnabled }

        let workingReport = ProgramStatusReport(
            state: .working,
            kind: .none,
            progress: 40,
            id: nil,
            app: "claude-code",
            title: nil,
            message: "Editing file"
        )

        state.handleProgramStatus(
            surfaceId: "surface-1",
            report: workingReport,
            remoteHostId: nil,
            remoteHostName: nil,
            workingDirectory: "/tmp/project"
        )
        XCTAssertTrue(
            state.sessions.isEmpty,
            "Local OSC 7501 reports must be ignored when Agent Hooks are disabled"
        )

        hooksEnabled = true
        state.handleProgramStatus(
            surfaceId: "surface-1",
            report: workingReport,
            remoteHostId: nil,
            remoteHostName: nil,
            workingDirectory: "/tmp/project"
        )
        let key = AppState.osc7501SessionKey(forSurfaceId: "surface-1")
        XCTAssertNotNil(state.sessions[key])

        hooksEnabled = false
        state.handleProgramStatus(
            surfaceId: "surface-1",
            report: workingReport,
            remoteHostId: nil,
            remoteHostName: nil,
            workingDirectory: "/tmp/project"
        )
        XCTAssertNil(
            state.sessions[key],
            "Disabling Agent Hooks must clear previously synthesized local OSC 7501 sessions"
        )
    }

    func testClearAllSessionsForHooksDisabledClearsState() {
        let state = AppState()
        var snapshot = SessionSnapshot(startTime: Date())
        snapshot.source = "claude"
        snapshot.status = .running
        snapshot.adeckSurfaceId = "surface-2"
        state.sessions["session-1"] = snapshot
        state.activeSessionId = "session-1"
        state.refreshDerivedState()
        XCTAssertEqual(state.totalSessionCount, 1)

        state.clearAllSessionsForHooksDisabled()

        XCTAssertTrue(state.sessions.isEmpty)
        XCTAssertTrue(state.programStatusStates.isEmpty)
        XCTAssertEqual(state.totalSessionCount, 0)
        XCTAssertEqual(state.activeSessionCount, 0)
    }

    func testDetectCLIInstalledIgnoresStrayDotDirectoriesAndRequiresBinaryOrApp() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("agent-detect-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        let binDir = root.appendingPathComponent("bin")
        let appsDir = root.appendingPathComponent("Applications")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Create stray dot-directories (e.g. left by skill managers or uninstalled tools).
        for dotDir in [
            ".hermes", ".qwen", ".copilot", ".kimi", ".kiro", ".pi/agent",
            ".gemini", ".trae", ".claude", ".codex", ".config/opencode",
        ] {
            try fm.createDirectory(
                at: home.appendingPathComponent(dotDir),
                withIntermediateDirectories: true
            )
        }

        // A directory with the same name as a CLI binary must not match as an executable.
        try fm.createDirectory(at: binDir.appendingPathComponent("hermes"), withIntermediateDirectories: true)

        for source in [
            "hermes", "qwen", "copilot", "kimi", "kiro", "pi",
            "gemini", "trae", "traecli", "google-antigravity", "claude", "codex", "opencode",
        ] {
            XCTAssertFalse(
                ConfigInstaller.detectCLIInstalled(
                    source: source,
                    searchDirectories: [binDir.path],
                    applicationDirectories: [appsDir.path],
                    homeDirectory: home.path,
                    fileManager: fm
                ),
                "Stray dot-directory must not mark '\(source)' as installed"
            )
        }

        // Install real executable binaries for agy, traecli, and claude.
        func makeExecutable(_ name: String) throws {
            let url = binDir.appendingPathComponent(name)
            try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try makeExecutable("agy")
        try makeExecutable("traecli")
        try makeExecutable("claude")

        XCTAssertTrue(ConfigInstaller.detectCLIInstalled(
            source: "google-antigravity",
            searchDirectories: [binDir.path],
            applicationDirectories: [appsDir.path],
            homeDirectory: home.path,
            fileManager: fm
        ))
        XCTAssertFalse(ConfigInstaller.detectCLIInstalled(
            source: "gemini",
            searchDirectories: [binDir.path],
            applicationDirectories: [appsDir.path],
            homeDirectory: home.path,
            fileManager: fm
        ), "Installing agy must not falsely detect Gemini CLI")

        XCTAssertTrue(ConfigInstaller.detectCLIInstalled(
            source: "traecli",
            searchDirectories: [binDir.path],
            applicationDirectories: [appsDir.path],
            homeDirectory: home.path,
            fileManager: fm
        ))
        XCTAssertFalse(ConfigInstaller.detectCLIInstalled(
            source: "trae",
            searchDirectories: [binDir.path],
            applicationDirectories: [appsDir.path],
            homeDirectory: home.path,
            fileManager: fm
        ), "Installing traecli must not falsely detect Trae IDE")

        XCTAssertTrue(ConfigInstaller.detectCLIInstalled(
            source: "claude",
            searchDirectories: [binDir.path],
            applicationDirectories: [appsDir.path],
            homeDirectory: home.path,
            fileManager: fm
        ))

        // Installing an IDE .app bundle detects the IDE agent.
        try fm.createDirectory(at: appsDir.appendingPathComponent("Kiro.app"), withIntermediateDirectories: true)
        XCTAssertTrue(ConfigInstaller.detectCLIInstalled(
            source: "kiro",
            searchDirectories: [binDir.path],
            applicationDirectories: [appsDir.path],
            homeDirectory: home.path,
            fileManager: fm
        ))
    }

    func testShouldManageCLIGatesOnInstallationUnlessExplicitlyOverridden() {
        XCTAssertTrue(
            ConfigInstaller.shouldManageCLI(
                source: "claude",
                defaults: defaults,
                isInstalled: { _ in true }
            )
        )
        XCTAssertFalse(
            ConfigInstaller.shouldManageCLI(
                source: "hermes",
                defaults: defaults,
                isInstalled: { _ in false }
            ),
            "Uninstalled CLI without explicit preference must default to disabled"
        )

        defaults.set(true, forKey: "cli_enabled_hermes")
        XCTAssertTrue(
            ConfigInstaller.shouldManageCLI(
                source: "hermes",
                defaults: defaults,
                isInstalled: { _ in false }
            ),
            "Explicit user opt-in must override auto-detection"
        )

        defaults.set(false, forKey: "cli_enabled_claude")
        XCTAssertFalse(
            ConfigInstaller.shouldManageCLI(
                source: "claude",
                defaults: defaults,
                isInstalled: { _ in true }
            ),
            "Explicit user opt-out must disable even an installed CLI"
        )
    }
}
