import Foundation
import XCTest
@testable import AdeckHUD

final class CursorStatusIndicatorsConfigTests: XCTestCase {
    func testFlipsShowStatusIndicatorsToTrueWhilePreservingOtherSettings() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = dir.appendingPathComponent("cli-config.json").path
        let initial = """
        {
          "version": 1,
          "permissions": {
            "allow": ["Shell(ls)"],
            "deny": []
          },
          "display": {
            "showLineNumbers": false,
            "showThinkingBlocks": true,
            "showStatusIndicators": false,
            "mode": "zen"
          },
          "notifications": true
        }
        """
        try initial.write(toFile: path, atomically: true, encoding: .utf8)

        XCTAssertTrue(ConfigInstaller.enableCursorStatusIndicatorsConfig(configPath: path))

        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let display = try XCTUnwrap(parsed["display"] as? [String: Any])
        XCTAssertEqual(display["showStatusIndicators"] as? Bool, true)
        XCTAssertEqual(display["showLineNumbers"] as? Bool, false)
        XCTAssertEqual(display["showThinkingBlocks"] as? Bool, true)
        XCTAssertEqual(display["mode"] as? String, "zen")
        XCTAssertEqual(parsed["version"] as? Int, 1)
        XCTAssertEqual(parsed["notifications"] as? Bool, true)
        let permissions = try XCTUnwrap(parsed["permissions"] as? [String: Any])
        XCTAssertEqual(permissions["allow"] as? [String], ["Shell(ls)"])
    }

    func testInsertsDisplayObjectWhenMissing() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = dir.appendingPathComponent("cli-config.json").path
        let initial = """
        {
          "version": 1,
          "editor": {
            "vimMode": false
          }
        }
        """
        try initial.write(toFile: path, atomically: true, encoding: .utf8)

        XCTAssertTrue(ConfigInstaller.enableCursorStatusIndicatorsConfig(configPath: path))

        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let display = try XCTUnwrap(parsed["display"] as? [String: Any])
        XCTAssertEqual(display["showStatusIndicators"] as? Bool, true)
        let editor = try XCTUnwrap(parsed["editor"] as? [String: Any])
        XCTAssertEqual(editor["vimMode"] as? Bool, false)
    }

    func testNoOpsWhenAlreadyEnabled() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = dir.appendingPathComponent("cli-config.json").path
        let initial = """
        {
          "version": 1,
          "display": {
            "showStatusIndicators": true
          }
        }
        """
        try initial.write(toFile: path, atomically: true, encoding: .utf8)

        XCTAssertTrue(ConfigInstaller.enableCursorStatusIndicatorsConfig(configPath: path))
        let after = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertEqual(after, initial)
    }

    func testDoesNotCreateMissingConfigFile() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = dir.appendingPathComponent("cli-config.json").path
        XCTAssertFalse(ConfigInstaller.enableCursorStatusIndicatorsConfig(configPath: path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testRefusesToOverwriteInvalidJSON() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = dir.appendingPathComponent("cli-config.json").path
        let broken = "{ not valid json"
        try broken.write(toFile: path, atomically: true, encoding: .utf8)

        XCTAssertFalse(ConfigInstaller.enableCursorStatusIndicatorsConfig(configPath: path))
        let after = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertEqual(after, broken)
    }

    func testSanitizeCursorHooksRemovesInvalidKeysAndDeadAgentHookEntries() {
        let dirtyHooks: [String: Any] = [
            "beforeEditFile": [
                ["command": "'/Applications/Adeck.app/Contents/MacOS/adeck' +agent-hook --source=cursor"],
            ],
            "afterEdit": [
                ["command": "'/Applications/Adeck.app/Contents/MacOS/adeck' +agent-hook --source=cursor"],
            ],
            "workspaceOpen": [
                ["command": "'/Applications/Adeck.app/Contents/MacOS/adeck' +agent-hook --source=cursor"],
            ],
            "stop": [
                ["command": "'/Applications/Adeck.app/Contents/MacOS/adeck' +agent-hook --source=cursor"],
                ["command": "/Users/test/.adeck/adeck-bridge --source cursor --event stop"],
                ["command": "/Applications/Other.app/hook --source cursor"],
            ],
        ]

        XCTAssertTrue(
            ConfigInstaller.hasStaleCursorHookConfig(root: ["version": 1], hooks: dirtyHooks)
        )

        let cleaned = ConfigInstaller.sanitizeCursorHooks(dirtyHooks)
        XCTAssertNil(cleaned["beforeEditFile"])
        XCTAssertNil(cleaned["afterEdit"])
        XCTAssertNil(cleaned["workspaceOpen"])

        let stopEntries = cleaned["stop"] as? [[String: Any]]
        XCTAssertEqual(stopEntries?.count, 2)
        XCTAssertEqual(
            stopEntries?.compactMap { $0["command"] as? String },
            [
                "/Users/test/.adeck/adeck-bridge --source cursor --event stop",
                "/Applications/Other.app/hook --source cursor",
            ]
        )

        XCTAssertFalse(
            ConfigInstaller.hasStaleCursorHookConfig(root: ["version": 1], hooks: cleaned)
        )
        XCTAssertTrue(
            ConfigInstaller.hasStaleCursorHookConfig(root: [:], hooks: cleaned),
            "Missing top-level version should trigger repair"
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cursor-status-config-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
