import AdeckCore
import Foundation
import XCTest
@testable import AdeckHUD

final class AgentControlSkillInstallerTests: XCTestCase {
    func testInstallsCanonicalSkillUnderAdeckHomeWithGlobalSymlinksAndDebugIsolation() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-skill-installer-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let fm = FileManager.default
        let claudeDir = home.appendingPathComponent(".claude", isDirectory: true)
        let codexDir = home.appendingPathComponent(".codex", isDirectory: true)
        let cursorDir = home.appendingPathComponent(".cursor", isDirectory: true)
        try fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: codexDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: cursorDir, withIntermediateDirectories: true)

        // Pre-create a user-maintained skill in ~/.codex/skills/adeck-control/SKILL.md
        // without the Adeck managed marker; install and uninstall must preserve it.
        let userSkillDir = codexDir.appendingPathComponent("skills/adeck-control", isDirectory: true)
        let userSkillFile = userSkillDir.appendingPathComponent("SKILL.md")
        try fm.createDirectory(at: userSkillDir, withIntermediateDirectories: true)
        let customContent = "# User Custom Skill\nDo not overwrite."
        try customContent.write(to: userSkillFile, atomically: true, encoding: .utf8)

        // Pre-create a legacy Adeck-managed real directory under ~/.agents/skills and ~/.cursor/skills
        // to verify Release install migrates ~/.agents/skills to a symlink and removes legacy duplicates.
        let legacyGlobalDir = home.appendingPathComponent(".agents/skills/adeck-control", isDirectory: true)
        try fm.createDirectory(at: legacyGlobalDir, withIntermediateDirectories: true)
        try ConfigInstaller.agentControlSkillContent.write(
            to: legacyGlobalDir.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
        let legacyCursorDir = cursorDir.appendingPathComponent("skills/adeck-control", isDirectory: true)
        try fm.createDirectory(at: legacyCursorDir, withIntermediateDirectories: true)
        try ConfigInstaller.agentControlSkillContent.write(
            to: legacyCursorDir.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )

        ConfigInstaller.installAgentControlSkill(
            homeDir: home.path,
            codexHomeDir: codexDir.path,
            bundleIdentifier: "dev.adeck.mac",
            fm: fm
        )

        let canonicalDir = home.appendingPathComponent(".adeck/skills/adeck-control").standardizedFileURL.path
        let canonicalSkill = (canonicalDir as NSString).appendingPathComponent("SKILL.md")
        let globalLink = home.appendingPathComponent(".agents/skills/adeck-control").path
        let claudeLink = claudeDir.appendingPathComponent("skills/adeck-control").path

        XCTAssertTrue(fm.fileExists(atPath: canonicalSkill))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: globalLink), canonicalDir)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: claudeLink), canonicalDir)
        XCTAssertFalse(fm.fileExists(atPath: legacyCursorDir.path))

        let installedText = try String(contentsOfFile: canonicalSkill, encoding: .utf8)
        XCTAssertTrue(installedText.contains("adeck +ctl"))
        XCTAssertTrue(installedText.contains("adeck +ctl agent list"))
        XCTAssertTrue(installedText.contains("adeck +ctl agent send"))
        XCTAssertTrue(installedText.contains("adeck +ctl daemon bots"))
        XCTAssertTrue(installedText.contains("adeck +ctl daemon send"))
        XCTAssertTrue(installedText.contains("adeck +ctl bot list"))
        XCTAssertTrue(installedText.contains("adeck +ctl bot create"))
        XCTAssertTrue(installedText.contains("adeck +ctl bot update"))
        XCTAssertTrue(installedText.contains("adeck +ctl bot delete"))
        XCTAssertTrue(installedText.contains("adeck +ctl bot send"))
        XCTAssertTrue(installedText.contains("adeck +ctl worktree list"))
        XCTAssertTrue(installedText.contains("adeck +ctl worktree create"))
        XCTAssertTrue(installedText.contains("adeck +ctl worktree open"))
        XCTAssertTrue(installedText.contains("adeck +ctl worktree remove"))
        XCTAssertTrue(installedText.contains("--bot <id|name>"))
        XCTAssertTrue(installedText.contains(ConfigInstaller.agentControlSkillMarker))

        // Debug uninstall must NOT remove the Release-owned canonical skill or symlinks.
        ConfigInstaller.uninstallAgentControlSkill(
            homeDir: home.path,
            codexHomeDir: codexDir.path,
            bundleIdentifier: "dev.adeck.mac.debug",
            fm: fm
        )
        XCTAssertTrue(fm.fileExists(atPath: canonicalSkill))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: globalLink), canonicalDir)

        // Release uninstall cleans canonical storage and symlinks while preserving user files.
        ConfigInstaller.uninstallAgentControlSkill(
            homeDir: home.path,
            codexHomeDir: codexDir.path,
            bundleIdentifier: "dev.adeck.mac",
            fm: fm
        )
        XCTAssertFalse(fm.fileExists(atPath: canonicalSkill))
        XCTAssertThrowsError(try fm.destinationOfSymbolicLink(atPath: globalLink))
        XCTAssertThrowsError(try fm.destinationOfSymbolicLink(atPath: claudeLink))
        XCTAssertEqual(try String(contentsOf: userSkillFile, encoding: .utf8), customContent)
    }

    func testDebugInstallUpdatesOlderManagedSkillWithoutDowngradingNewerRelease() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-skill-debug-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let fm = FileManager.default
        let canonicalDir = home.appendingPathComponent(".adeck/skills/adeck-control", isDirectory: true)
        let canonicalSkill = canonicalDir.appendingPathComponent("SKILL.md")
        try fm.createDirectory(at: canonicalDir, withIntermediateDirectories: true)

        // Legacy managed skill (no version tag => version 0) should be updated by Debug.
        let legacyManaged = """
        ---
        name: adeck-control
        description: Legacy description without @<bot>
        ---
        \(ConfigInstaller.agentControlSkillMarker)
        # Old Skill
        """
        try legacyManaged.write(to: canonicalSkill, atomically: true, encoding: .utf8)

        ConfigInstaller.installAgentControlSkill(
            homeDir: home.path,
            bundleIdentifier: "dev.adeck.mac.debug",
            fm: fm
        )

        let upgradedText = try String(contentsOf: canonicalSkill, encoding: .utf8)
        XCTAssertTrue(upgradedText.contains("@<bot>"))
        XCTAssertTrue(upgradedText.contains("adeck +ctl worktree"))
        XCTAssertGreaterThanOrEqual(ConfigInstaller.agentControlSkillVersion(in: upgradedText), 3)

        // A newer Release skill (higher version tag) must NOT be downgraded by an older Debug build.
        let futureReleaseSkill = """
        ---
        name: adeck-control
        description: Future release skill
        ---
        \(ConfigInstaller.agentControlSkillMarker)
        <!-- adeck-skill-version: 999 -->
        # Future Skill
        """
        try futureReleaseSkill.write(to: canonicalSkill, atomically: true, encoding: .utf8)

        ConfigInstaller.installAgentControlSkill(
            homeDir: home.path,
            bundleIdentifier: "dev.adeck.mac.debug",
            fm: fm
        )
        let preservedText = try String(contentsOf: canonicalSkill, encoding: .utf8)
        XCTAssertEqual(preservedText, futureReleaseSkill)
    }

    func testControlSocketPathsIsolateDebugAndRelease() {
        let env = ["TMPDIR": "/tmp/custom-tmp/"]
        XCTAssertEqual(
            SocketPath.ctlHostPath(bundleIdentifier: "dev.adeck.mac", uid: 501, environment: env),
            "/tmp/custom-tmp/adeck-501.ctl.sock"
        )
        XCTAssertEqual(
            SocketPath.ctlHostPath(bundleIdentifier: "dev.adeck.mac.debug", uid: 501, environment: env),
            "/tmp/custom-tmp/adeck-501-debug.ctl.sock"
        )
        XCTAssertEqual(
            SocketPath.agentHostPath(bundleIdentifier: "dev.adeck.mac", uid: 501, environment: env),
            "/tmp/custom-tmp/adeck-501.agent.sock"
        )
        XCTAssertEqual(
            SocketPath.agentHostPath(bundleIdentifier: "dev.adeck.mac.debug", uid: 501, environment: env),
            "/tmp/custom-tmp/adeck-501-debug.agent.sock"
        )
    }
}
