import AdeckCore
import AdeckHUD
import Cocoa
import Security
import Sparkle

/// One-shot loopback feed request written by `Desktop/Mac/dist/upgrade_local_release.sh`
/// to trigger a live local Sparkle upgrade on an already-running `/Applications/Adeck.app`.
struct LocalSparkleFeedRequest: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let maxAge: TimeInterval = 5 * 60

    let version: Int
    let feedURL: String
    let requestedAt: Date
    let targetBundlePath: String?
    let autoConfirm: Bool?
}

enum AdeckUpdateFeed {
    /// Official (Cloud) builds publish releases directly on the main source repository.
    static let officialReleaseRepository = "tbruceyu/adeck"
    /// Standalone builds publish releases and Sparkle feeds on the dedicated standalone repository.
    static let standaloneReleaseRepository = "tbruceyu/adeck-standalone"
    /// Developer ID team identifier required for Sparkle in-place cross-edition upgrades.
    static let officialSigningTeamIdentifier = "7836NQDV3Q"
    static let officialDownloadURL = URL(string: "https://github.com/\(officialReleaseRepository)/releases/latest")!
    static let localOverrideEnvKey = "ADECK_UPDATE_FEED_URL"
    static let localFeedRequestFileName = "local-sparkle-feed.json"

    static func releaseRepository(
        for edition: AppBuildEdition = CloudExtensionBootstrap.buildEdition
    ) -> String {
        switch edition {
        case .official:
            return officialReleaseRepository
        case .standalone:
            return standaloneReleaseRepository
        }
    }

    static var releaseRepository: String {
        releaseRepository(for: CloudExtensionBootstrap.buildEdition)
    }

    static func releasesPageURL(
        for edition: AppBuildEdition = CloudExtensionBootstrap.buildEdition
    ) -> URL {
        URL(string: "https://github.com/\(releaseRepository(for: edition))/releases")!
    }

    /// Canonical update feed URL for the given edition.
    /// Adeck currently distributes updates exclusively via the Release (stable)
    /// channel rather than a separate Nightly/tip channel.
    static func feedURL(
        for edition: AppBuildEdition = CloudExtensionBootstrap.buildEdition
    ) -> String {
        stableFeedURL(for: edition)
    }

    static func stableFeedURL(
        for edition: AppBuildEdition = CloudExtensionBootstrap.buildEdition
    ) -> String {
        "https://github.com/\(releaseRepository(for: edition))/releases/download/appcast/appcast.xml"
    }

    static func tipFeedURL(
        for edition: AppBuildEdition = CloudExtensionBootstrap.buildEdition
    ) -> String {
        "https://github.com/\(releaseRepository(for: edition))/releases/download/nightly/appcast.xml"
    }

    static var stable: String {
        stableFeedURL(for: CloudExtensionBootstrap.buildEdition)
    }

    static var tip: String {
        tipFeedURL(for: CloudExtensionBootstrap.buildEdition)
    }

    /// Reads the Mach-O code-signing Team ID of an app bundle without spawning subprocesses.
    static func bundleSigningTeamIdentifier(bundleURL: URL = Bundle.main.bundleURL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode else {
            return nil
        }
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &info) == errSecSuccess,
              let dict = info as? [String: Any] else {
            return nil
        }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Returns `true` when Sparkle can safely replace this Standalone bundle
    /// in place with an Official build signed by the same Developer ID team.
    static func canUpgradeInPlaceToOfficial(
        edition: AppBuildEdition = CloudExtensionBootstrap.buildEdition,
        isDebugBuild: Bool,
        isHomebrewInstall: Bool,
        signingTeamIdentifier: String?
    ) -> Bool {
        guard edition == .standalone, !isDebugBuild, !isHomebrewInstall else {
            return false
        }
        return signingTeamIdentifier == officialSigningTeamIdentifier
    }

    static func localUpgradeNotificationName(
        bundleID: String = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
    ) -> Notification.Name {
        Notification.Name("\(bundleID).localSparkleUpgrade")
    }

    static func localFeedRequestURL(
        baseDirectoryURL: URL? = nil,
        bundleID: String = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
    ) -> URL {
        let dir = baseDirectoryURL ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(bundleID, isDirectory: true)
        return dir.appendingPathComponent(localFeedRequestFileName)
    }

    /// Validates a loopback-only Sparkle appcast URL (`127.0.0.1`, `localhost`, or `::1`)
    /// with no embedded credentials. Non-loopback hosts are strictly rejected so
    /// production update feeds cannot be hijacked.
    static func validateLoopbackFeedURL(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1",
              components.user == nil,
              components.password == nil,
              let url = components.url else {
            return nil
        }
        return url.absoluteString
    }

    /// Returns a validated loopback-only Sparkle appcast URL when `ADECK_UPDATE_FEED_URL`
    /// is set in the process environment for local loopback update testing.
    static func localOverrideFeedURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        validateLoopbackFeedURL(environment[localOverrideEnvKey])
    }

    /// Reads and validates a fresh one-shot local Sparkle upgrade request written
    /// by `Desktop/Mac/dist/upgrade_local_release.sh`. Expired or malformed files are
    /// removed automatically so normal update checks always return to the GitHub feed.
    static func localFeedRequest(
        baseDirectoryURL: URL? = nil,
        bundlePath: String = Bundle.main.bundlePath,
        now: Date = Date()
    ) -> LocalSparkleFeedRequest? {
        let url = localFeedRequestURL(baseDirectoryURL: baseDirectoryURL)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url),
              let request = try? decoder.decode(LocalSparkleFeedRequest.self, from: data),
              request.version == LocalSparkleFeedRequest.currentVersion,
              let validFeedURL = validateLoopbackFeedURL(request.feedURL) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }

        let age = now.timeIntervalSince(request.requestedAt)
        guard age >= -60, age <= LocalSparkleFeedRequest.maxAge else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }

        if let targetPath = request.targetBundlePath, !targetPath.isEmpty {
            let normalizedTarget = URL(fileURLWithPath: targetPath)
                .standardizedFileURL
                .resolvingSymlinksInPath()
                .path
            let normalizedBundle = URL(fileURLWithPath: bundlePath)
                .standardizedFileURL
                .resolvingSymlinksInPath()
                .path
            guard normalizedTarget == normalizedBundle else {
                return nil
            }
        }

        return LocalSparkleFeedRequest(
            version: request.version,
            feedURL: validFeedURL,
            requestedAt: request.requestedAt,
            targetBundlePath: request.targetBundlePath,
            autoConfirm: request.autoConfirm
        )
    }

    static func clearLocalFeedRequest(baseDirectoryURL: URL? = nil) {
        let url = localFeedRequestURL(baseDirectoryURL: baseDirectoryURL)
        try? FileManager.default.removeItem(at: url)
    }

    static func activeLocalOverrideFeedURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        baseDirectoryURL: URL? = nil,
        bundlePath: String = Bundle.main.bundlePath,
        now: Date = Date()
    ) -> String? {
        if let envFeed = localOverrideFeedURL(environment: environment) {
            return envFeed
        }
        return localFeedRequest(
            baseDirectoryURL: baseDirectoryURL,
            bundlePath: bundlePath,
            now: now
        )?.feedURL
    }

    static func shouldAutoConfirmLocalOverride(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        baseDirectoryURL: URL? = nil,
        bundlePath: String = Bundle.main.bundlePath,
        now: Date = Date()
    ) -> Bool {
        if localOverrideFeedURL(environment: environment) != nil,
           environment["ADECK_UPDATE_AUTO_CONFIRM"] == "1" {
            return true
        }
        return localFeedRequest(
            baseDirectoryURL: baseDirectoryURL,
            bundlePath: bundlePath,
            now: now
        )?.autoConfirm == true
    }
}

/// Custom Sparkle version comparator used strictly during a one-shot
/// Standalone -> Official edition upgrade. When the Official feed publishes
/// the exact same `CFBundleVersion` as the currently installed Standalone
/// build, this returns `.orderedAscending` for that comparison so Sparkle
/// permits an in-place cross-edition upgrade while preserving ordering
/// between distinct appcast entries and blocking downgrades.
final class EditionUpgradeVersionComparator: NSObject, SUVersionComparison {
    private let installedVersion: String?
    private let baseComparator: SUStandardVersionComparator

    init(
        installedVersion: String? = AppBuildInfo.current.build,
        baseComparator: SUStandardVersionComparator = .default
    ) {
        self.installedVersion = installedVersion
        self.baseComparator = baseComparator
        super.init()
    }

    func compareVersion(_ versionA: String, toVersion versionB: String) -> ComparisonResult {
        let standard = baseComparator.compareVersion(versionA, toVersion: versionB)
        if standard == .orderedSame,
           let installedVersion,
           versionA == installedVersion,
           versionB == installedVersion {
            return .orderedAscending
        }
        return standard
    }
}

extension UpdateDriver: SPUUpdaterDelegate {
    func feedURLString(for updater: SPUUpdater) -> String? {
        if let localFeed = AdeckUpdateFeed.activeLocalOverrideFeedURL() {
            lastCheckedFeedURL = localFeed
            AppDelegate.logger.info("Using local Sparkle update feed override: \(localFeed)")
            return localFeed
        }

        let targetEdition = activeTargetEdition
        // Always check the Release (stable) appcast feed; Nightly/tip builds
        // are not published as a separate Sparkle channel.
        let url = AdeckUpdateFeed.feedURL(for: targetEdition)
        lastCheckedFeedURL = url
        return url
    }

    func versionComparator(for updater: SPUUpdater) -> (any SUVersionComparison)? {
        guard pendingOfficialEditionUpgrade else { return nil }
        return EditionUpgradeVersionComparator()
    }

    /// Called when an update is scheduled to install silently,
    /// which occurs when `auto-update = download`.
    ///
    /// When `auto-update = check`, Sparkle will call the corresponding
    /// delegate method on the responsible driver instead.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        viewModel.state = .installing(.init(
            appcastItem: item,
            retryTerminatingApplication: immediateInstallHandler,
            targetEdition: activeTargetEdition
        ))
        AppDelegate.logger.info("Version: \(item.displayVersionString) installed silently, waiting for relaunch...")
        // Even when hasUnobtrusiveTarget is false, we don't show the alert immediately.
        // We wait until the user manually checks for updates or relaunches.
        return true
    }
}
