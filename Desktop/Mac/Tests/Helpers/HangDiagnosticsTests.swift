import AdeckCore
import Foundation
import Testing
@testable import Adeck

@Suite
@MainActor
struct HangDiagnosticsTests {
    @Test
    func reportRootLivesUnderTheUsersLibraryLogsDirectory() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)

        #expect(
            HangDiagnostics.reportRootURL(homeDirectory: home, bundleIdentifier: "dev.adeck.mac").path
                == "/Users/tester/Library/Logs/Adeck/Hangs"
        )
        #expect(
            HangDiagnostics.reportRootURL(homeDirectory: home, bundleIdentifier: "dev.adeck.mac.debug").path
                == "/Users/tester/Library/Logs/Adeck Debug/Hangs"
        )
    }

    @Test(arguments: [
        ("runningboardd[405:123] [app<dev.adeck.mac>:997] Ignoring jetsam update because this process is not memory-managed", "unconfirmed"),
        ("kernel[0:123] memorystatus: killing process 1997 (adeck) due to memory pressure", "unconfirmed"),
        ("kernel[0:123] memorystatus: killing process 997 (adeck) due to memory pressure", "memory-pressure kill"),
        ("ReportCrash[800:123] PID 997 exceeded the memory high watermark; Invoking ReportMemoryException with corpse.", "memory high-watermark"),
        ("ReportCrash[800:123] pid=997 EXC_BAD_ACCESS", "native crash"),
        ("runningboardd[405:123] [app<dev.adeck.mac>:997] exited due to signal 9", "SIGKILL"),
        ("runningboardd[405:123] [app<dev.adeck.mac>:997] termination reported by launchd (0, 0, 256)", "unconfirmed")
    ])
    func exitReasonsRequireEvidenceForTheCorrectProcess(record: String, expected: String) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("system.log")
        try record.write(to: log, atomically: true, encoding: .utf8)
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", HangDiagnostics.exitReasonScript + "\nclassify_exit \"$1\" 997", "test", log.path]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(String(data: data, encoding: .utf8)?.hasPrefix(expected) == true)
    }

    @Test
    func buildInfoResolvesCommitMetadataForDiagnostics() {
        let info = AppBuildInfo(infoDictionary: [
            "CFBundleShortVersionString": "0.2.6",
            "CFBundleVersion": "660",
            "AdeckCommit": "af3ebbd91c0d4e5f6a7b8c9d0e1f2a3b4c5d6e7f",
        ])
        #expect(info.commit == "af3ebbd91c0d4e5f6a7b8c9d0e1f2a3b4c5d6e7f")
        #expect(info.shortCommit == "af3ebbd")
    }
}
