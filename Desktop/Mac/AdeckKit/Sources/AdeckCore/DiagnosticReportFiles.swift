import Foundation

/// File-based evidence survives application restarts and unified-log rotation.
public enum DiagnosticReportFiles {
    public static func nativeCrashDirectory(
        homeDirectory: URL,
        environment: [String: String],
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> URL {
        let state = environment["XDG_STATE_HOME"].flatMap { value in
            value.hasPrefix("/") ? URL(fileURLWithPath: value, isDirectory: true) : nil
        } ?? homeDirectory.appendingPathComponent(".local/state", isDirectory: true)
        let crashSubdir = SocketPath.isDebugBundleIdentifier(bundleIdentifier)
            ? "ghostty-debug/crash"
            : "ghostty/crash"
        return state.appendingPathComponent(crashSubdir, isDirectory: true)
    }

    public static func copyReports(
        to destination: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        systemDiagnosticsDirectory: URL = URL(fileURLWithPath: "/Library/Logs/DiagnosticReports"),
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let logs = homeDirectory.appendingPathComponent("Library/Logs", isDirectory: true)
        try copyRecent(from: logs.appendingPathComponent("DiagnosticReports"),
                       to: destination.appendingPathComponent("macos-user")) { url in
            let name = url.lastPathComponent.lowercased()
            return ["adeck", "ghostty"].contains { name.contains($0) }
        }
        try copyRecent(from: systemDiagnosticsDirectory,
                       to: destination.appendingPathComponent("macos-system")) { url in
            let name = url.lastPathComponent.lowercased()
            return ["adeck", "ghostty", "jetsamevent"].contains { name.contains($0) }
        }
        try copyRecent(
            from: nativeCrashDirectory(
                homeDirectory: homeDirectory,
                environment: environment,
                bundleIdentifier: bundleIdentifier
            ),
            to: destination.appendingPathComponent("native")
        ) { $0.pathExtension == "ghosttycrash" }

        let hangsSubdir = SocketPath.isDebugBundleIdentifier(bundleIdentifier)
            ? "Adeck Debug/Hangs"
            : "Adeck/Hangs"
        let hangs = logs.appendingPathComponent(hangsSubdir, isDirectory: true)
        let hangDestination = destination.appendingPathComponent("hangs", isDirectory: true)
        try copyRecent(from: hangs, to: hangDestination) { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        let watchdog = hangs.appendingPathComponent("watchdog.log")
        if fm.fileExists(atPath: watchdog.path) {
            try fm.createDirectory(at: hangDestination, withIntermediateDirectories: true)
            try fm.copyItem(at: watchdog, to: hangDestination.appendingPathComponent("watchdog.log"))
        }
    }

    private static func copyRecent(
        from source: URL,
        to destination: URL,
        matching predicate: (URL) -> Bool
    ) throws {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: source, includingPropertiesForKeys: [.contentModificationDateKey, .isSymbolicLinkKey]
        ) else { return }
        let recent = files.filter { url in
            (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true && predicate(url)
        }.sorted {
            let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lhs > rhs
        }.prefix(5)
        guard !recent.isEmpty else { return }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for file in recent {
            try fm.copyItem(at: file, to: destination.appendingPathComponent(file.lastPathComponent))
        }
    }
}
