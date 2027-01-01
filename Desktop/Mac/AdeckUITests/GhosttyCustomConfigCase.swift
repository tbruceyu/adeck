//
//  GhosttyCustomConfigCase.swift
//  Ghostty
//
//  Created by luca on 16.10.2025.
//

import XCTest

class GhosttyCustomConfigCase: XCTestCase {
    /// Run UI tests when invoked from Xcode IDE or when explicitly enabled from
    /// CLI verification scripts via `ADECK_RUN_UI_TESTS=1`.
    override class var defaultTestSuite: XCTestSuite {
        // https://lldb.llvm.org/cpp_reference/PlatformDarwin_8cpp_source.html#:~:text==%20%22-,IDE_DISABLED_OS_ACTIVITY_DT_MODE
        let env = ProcessInfo.processInfo.environment
        let cliEnabled = env["ADECK_RUN_UI_TESTS"] == "1"
            || env["ADECK_RUN_UI_TESTS"]?.lowercased() == "true"

        if env["IDE_DISABLED_OS_ACTIVITY_DT_MODE"] != nil || cliEnabled {
            return XCTestSuite(forTestCaseClass: Self.self)
        } else {
            return XCTestSuite(name: "Skipping \(className())")
        }
    }

    static let defaultsSuiteName: String = "GHOSTTY_UI_TESTS"

    private let isolatedRunDir: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("adeck-uitest-\(UUID().uuidString)", isDirectory: true)
    private lazy var configFile: URL = isolatedRunDir
        .appendingPathComponent("config.ghostty")

    override func setUpWithError() throws {
        continueAfterFailure = false
        try FileManager.default.createDirectory(
            at: isolatedRunDir,
            withIntermediateDirectories: true
        )
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: isolatedRunDir)
    }

    func updateConfig(_ newConfig: String) throws {
        try FileManager.default.createDirectory(
            at: isolatedRunDir,
            withIntermediateDirectories: true
        )
        try newConfig.write(to: configFile, atomically: true, encoding: .utf8)
    }

    func ghosttyApplication(defaultsSuite: String = GhosttyCustomConfigCase.defaultsSuiteName) throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments.append(contentsOf: ["-ApplePersistenceIgnoreState", "YES"])
        app.launchEnvironment["GHOSTTY_CONFIG_PATH"] = configFile.path
        app.launchEnvironment["GHOSTTY_USER_DEFAULTS_SUITE"] = defaultsSuite
        // Isolate Agent Control sockets so UI tests never interfere with a
        // running Release or developer Debug instance of Adeck.
        app.launchEnvironment["ADECK_CTL_SOCKET_PATH"] = isolatedRunDir
            .appendingPathComponent("ctl.sock").path
        app.launchEnvironment["ADECK_AGENT_SOCKET_PATH"] = isolatedRunDir
            .appendingPathComponent("agent.sock").path
        return app
    }
}
