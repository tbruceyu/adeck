import Foundation
import XCTest
@testable import AdeckCore

final class DiagnosticReportFilesTests: XCTestCase {
    func testCopiesNativeCrashesWatchdogAndAdeckSystemReports() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let system = root.appendingPathComponent("system")
        let destination = root.appendingPathComponent("export")
        let fixtures = [
            "home/.local/state/ghostty/crash/event.ghosttycrash",
            "home/Library/Logs/Adeck/Hangs/watchdog.log",
            "home/Library/Logs/Adeck/Hangs/20261001-pid-997-unexpected-exit/metadata.txt",
            "home/Library/Logs/DiagnosticReports/adeck.ips",
            "home/Library/Logs/DiagnosticReports/Unrelated.ips",
            "system/JetsamEvent.ips"
        ]
        for fixture in fixtures { try writeFixture(root.appendingPathComponent(fixture)) }

        try DiagnosticReportFiles.copyReports(
            to: destination, homeDirectory: home, environment: [:], systemDiagnosticsDirectory: system)

        for expected in ["native/event.ghosttycrash", "hangs/watchdog.log",
                         "hangs/20261001-pid-997-unexpected-exit/metadata.txt",
                         "macos-user/adeck.ips", "macos-system/JetsamEvent.ips"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent(expected).path), expected)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("macos-user/Unrelated.ips").path))
    }

    func testXDGNativeCrashesAreBoundedToTheFiveNewestAndSkipSymlinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state")
        let destination = root.appendingPathComponent("export")
        let native = state.appendingPathComponent("ghostty/crash")
        for index in 0..<7 {
            let file = native.appendingPathComponent("\(index).ghosttycrash")
            try writeFixture(file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index))], ofItemAtPath: file.path)
        }
        try FileManager.default.createSymbolicLink(
            at: native.appendingPathComponent("link.ghosttycrash"),
            withDestinationURL: native.appendingPathComponent("0.ghosttycrash"))
        try DiagnosticReportFiles.copyReports(
            to: destination, homeDirectory: root.appendingPathComponent("missing-home"),
            environment: ["XDG_STATE_HOME": state.path], systemDiagnosticsDirectory: root.appendingPathComponent("missing-system"))
        let names = try FileManager.default.contentsOfDirectory(atPath: destination.appendingPathComponent("native").path)
        XCTAssertEqual(Set(names), Set((2..<7).map { "\($0).ghosttycrash" }))
    }

    func testDebugBundleIsolatesNativeCrashesAndHangReports() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let destination = root.appendingPathComponent("export-debug")
        try writeFixture(home.appendingPathComponent(".local/state/ghostty/crash/release.ghosttycrash"))
        try writeFixture(home.appendingPathComponent(".local/state/ghostty-debug/crash/debug.ghosttycrash"))
        try writeFixture(home.appendingPathComponent("Library/Logs/Adeck/Hangs/watchdog.log"))
        try writeFixture(home.appendingPathComponent("Library/Logs/Adeck Debug/Hangs/watchdog.log"))

        try DiagnosticReportFiles.copyReports(
            to: destination,
            homeDirectory: home,
            environment: [:],
            systemDiagnosticsDirectory: root.appendingPathComponent("missing-system"),
            bundleIdentifier: "dev.adeck.mac.debug"
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("native/debug.ghosttycrash").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("native/release.ghosttycrash").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("hangs/watchdog.log").path))
    }

    private func writeFixture(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("diagnostic fixture".utf8).write(to: url)
    }
}
