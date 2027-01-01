import Foundation
import MachO

/// Build edition reflecting whether optional Private Adeck Cloud extensions
/// are compiled into this binary (`official`) or omitted (`standalone`).
public enum AppBuildEdition: String, Sendable, Equatable {
    case standalone = "Standalone"
    case official = "Official"
}

/// Canonical build identity for Adeck (version, build number, Git commit, and Mach-O UUID).
/// Shared across About UI, Settings UI, DiagnosticsExporter, HangDiagnostics, and launch logs.
public struct AppBuildInfo: Sendable, Equatable {
    public let shortVersion: String?
    public let build: String?
    public let commit: String?

    public static var current: AppBuildInfo {
        AppBuildInfo(bundle: .main)
    }

    public init(bundle: Bundle = .main) {
        self.init(infoDictionary: bundle.infoDictionary)
    }

    public init(infoDictionary: [String: Any]?) {
        self.shortVersion = Self.cleanString(infoDictionary?["CFBundleShortVersionString"] as? String)
        self.build = Self.cleanString(infoDictionary?["CFBundleVersion"] as? String)
        self.commit = Self.cleanCommit(infoDictionary?["AdeckCommit"] as? String)
            ?? Self.cleanCommit(infoDictionary?["GhosttyCommit"] as? String)
    }

    public init(shortVersion: String?, build: String?, commit: String?) {
        self.shortVersion = Self.cleanString(shortVersion)
        self.build = Self.cleanString(build)
        self.commit = Self.cleanCommit(commit)
    }

    /// Shortened 7-character commit prefix for compact UI presentation.
    public var shortCommit: String? {
        guard let commit else { return nil }
        return commit.count > 7 ? String(commit.prefix(7)) : commit
    }

    /// GitHub commit URL when `commit` is a valid hexadecimal SHA.
    public var commitURL: URL? {
        guard let commit,
              commit.range(of: #"^[0-9a-fA-F]{7,40}$"#, options: .regularExpression) != nil
        else {
            return nil
        }
        return URL(string: "https://github.com/tbruceyu/adeck/commit/\(commit)")
    }

    /// Concise version string including build, short commit, and optional build
    /// edition when present, e.g. `0.2.6 (660 · af3ebbd · Standalone)`.
    public func displayVersion(fallback: String, edition: AppBuildEdition? = nil) -> String {
        let base = shortVersion ?? fallback
        var details: [String] = []
        if let build { details.append(build) }
        if let shortCommit { details.append(shortCommit) }
        if let edition { details.append(edition.rawValue) }
        guard !details.isEmpty else { return base }
        return "\(base) (\(details.joined(separator: " · ")))"
    }

    /// Single-line summary suitable for bug reports, logs, and clipboard copy.
    public func diagnosticSummary(
        appName: String = "Adeck",
        fallbackVersion: String = "unknown",
        includeFullCommit: Bool = false,
        edition: AppBuildEdition? = nil
    ) -> String {
        let version = shortVersion ?? fallbackVersion
        var parts: [String] = []
        if let build { parts.append("Build \(build)") }
        if let commitValue = includeFullCommit ? commit : shortCommit {
            parts.append("Commit \(commitValue)")
        }
        if let edition { parts.append("Edition \(edition.rawValue)") }
        if parts.isEmpty {
            return "\(appName) \(version)"
        }
        return "\(appName) \(version) (\(parts.joined(separator: ", ")))"
    }

    /// Reads the `LC_UUID` Mach-O UUID of the main loaded executable in-process
    /// without spawning external tools. Matches `dwarfdump --uuid` output format.
    public static func mainExecutableUUID() -> String? {
        guard let header = _dyld_get_image_header(0) else { return nil }
        return machOUUID(from: header)
    }

    private static func machOUUID(from header: UnsafePointer<mach_header>) -> String? {
        let magic = header.pointee.magic
        let headerSize: Int
        if magic == MH_MAGIC_64 || magic == MH_CIGAM_64 {
            headerSize = MemoryLayout<mach_header_64>.size
        } else if magic == MH_MAGIC || magic == MH_CIGAM {
            headerSize = MemoryLayout<mach_header>.size
        } else {
            return nil
        }

        let ncmds = header.pointee.ncmds
        var cmdPtr = UnsafeRawPointer(header).advanced(by: headerSize)
        for _ in 0..<ncmds {
            let loadCmd = cmdPtr.assumingMemoryBound(to: load_command.self).pointee
            if loadCmd.cmd == LC_UUID {
                let uuidCmd = cmdPtr.assumingMemoryBound(to: uuid_command.self).pointee
                let bytes = uuidCmd.uuid
                let uuid = UUID(uuid: bytes)
                return uuid.uuidString
            }
            guard loadCmd.cmdsize > 0 else { break }
            cmdPtr = cmdPtr.advanced(by: Int(loadCmd.cmdsize))
        }
        return nil
    }

    private static func cleanString(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.hasPrefix("$(")
        else {
            return nil
        }
        return trimmed
    }

    private static func cleanCommit(_ raw: String?) -> String? {
        guard let cleaned = cleanString(raw),
              cleaned.lowercased() != "unknown"
        else {
            return nil
        }
        return cleaned
    }
}
