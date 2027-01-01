import AdeckCore
import AdeckHUD
import AppKit
import Foundation
import SwiftUI
import Sparkle

class UpdateViewModel: ObservableObject {
    @Published var state: UpdateState = .idle

    /// The text to display for the current update state.
    /// Returns an empty string for idle state, progress percentages for downloading/extracting,
    /// or descriptive text for other states.
    var text: String {
        switch state {
        case .idle:
            return ""
        case .permissionRequest:
            return String(localized: "Enable automatic updates?")
        case .checking:
            return String(localized: "Checking for updates…")
        case .updateAvailable(let update):
            let version = update.appcastItem.displayVersionString
            if !version.isEmpty {
                return String(
                    format: String(localized: "Update Available: %@"),
                    version)
            }
            return String(localized: "Update Available")
        case .downloading(let download):
            if let expectedLength = download.expectedLength, expectedLength > 0 {
                let progress = Double(download.progress) / Double(expectedLength)
                return String(
                    format: String(localized: "Downloading: %.0f%%"),
                    progress * 100)
            }
            return String(localized: "Downloading…")
        case .extracting(let extracting):
            return String(
                format: String(localized: "Preparing: %.0f%%"),
                extracting.progress * 100)
        case .readyToInstall:
            return String(localized: "Restart to Complete Update")
        case let .installing(install):
            return install.appcastItem != nil
                ? String(localized: "Restart to Complete Update")
                : String(localized: "Installing…")
        case .notFound:
            return String(localized: "You're up to date")
        case .error(let err):
            return err.error.localizedDescription
        }
    }

    /// Compact title shown in the primary segment of the titlebar pill.
    var pillPrimaryTitle: String {
        switch state {
        case .updateAvailable(let update):
            let version = update.appcastItem.displayVersionString
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !version.isEmpty {
                return String(format: String(localized: "Update %@"), version)
            }
            return String(localized: "Update")
        case .readyToInstall(let ready):
            let version = (ready.appcastItem?.displayVersionString ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !version.isEmpty {
                return String(format: String(localized: "Restart %@"), version)
            }
            return String(localized: "Restart to Update")
        case .error:
            return String(localized: "Update Failed")
        default:
            return text
        }
    }

    /// Maximum width string for the primary pill label to avoid jitter during progress updates.
    var pillPrimaryMaxWidthTitle: String {
        switch state {
        case .downloading, .extracting:
            return maxWidthText
        default:
            return pillPrimaryTitle
        }
    }

    /// Whether the primary pill segment should show the `⌘U` shortcut hint.
    var pillShowsPrimaryShortcut: Bool {
        switch state {
        case .updateAvailable,
                .readyToInstall,
                .permissionRequest,
                .downloading,
                .extracting,
                .error:
            return true
        case .idle, .checking, .installing, .notFound:
            return false
        }
    }

    /// Whether the pill displays a trailing `Dismiss ⌥⇧U` segment.
    /// Active downloads, extractions, and installations omit quick-dismiss so
    /// users do not accidentally abort an in-flight update.
    var pillAllowsDismiss: Bool {
        switch state {
        case .updateAvailable,
                .readyToInstall,
                .permissionRequest,
                .notFound,
                .error:
            return true
        case .idle, .checking, .downloading, .extracting, .installing:
            return false
        }
    }

    /// The maximum width text for states that show progress.
    /// Used to prevent the pill from resizing as percentages change.
    var maxWidthText: String {
        switch state {
        case .downloading:
            return String(
                format: String(localized: "Downloading: %.0f%%"),
                100.0)
        case .extracting:
            return String(
                format: String(localized: "Preparing: %.0f%%"),
                100.0)
        default:
            return text
        }
    }

    /// The SF Symbol icon name for the current update state.
    var iconName: String? {
        switch state {
        case .idle:
            return nil
        case .permissionRequest:
            return "questionmark.circle"
        case .checking:
            return "arrow.triangle.2.circlepath"
        case .updateAvailable:
            return "arrow.down.circle.fill"
        case .downloading:
            return "arrow.down.circle"
        case .extracting:
            return "shippingbox"
        case .readyToInstall:
            return "arrow.clockwise.circle.fill"
        case .installing:
            return "power.circle"
        case .notFound:
            return "info.circle"
        case .error:
            return "exclamationmark.triangle.fill"
        }
    }

    /// A longer description for the current update state.
    /// Used in contexts like the command palette where more detail is helpful.
    var description: String {
        switch state {
        case .idle:
            return ""
        case .permissionRequest:
            return String(localized: "Configure automatic update preferences")
        case .checking:
            return String(localized: "Please wait while we check for available updates")
        case .updateAvailable(let update):
            return update.releaseNotes?.label
                ?? String(localized: "Download and install the latest version")
        case .downloading:
            return String(localized: "Downloading the update package")
        case .extracting:
            return String(localized: "Extracting and preparing the update")
        case .readyToInstall(let ready):
            if let version = ready.appcastItem?.displayVersionString, !version.isEmpty {
                return String(
                    format: String(localized: "The update is ready. Version: %@"),
                    version)
            }
            return String(localized: "The update is ready. Please restart the application to complete the installation.")
        case let .installing(install):
            if let item = install.appcastItem {
                return String(
                    format: String(localized: "The update is ready. Version: %@"),
                    item.displayVersionString)
            } else {
                return String(localized: "Installing update and preparing to restart")
            }
        case .notFound:
            return String(localized: "You're up to date")
        case .error(let err):
            return err.presentation.summary
        }
    }

    /// A badge to display for the current update state.
    /// Returns version numbers, progress percentages, or nil.
    var badge: String? {
        switch state {
        case .updateAvailable(let update):
            let version = update.appcastItem.displayVersionString
            return version.isEmpty ? nil : version
        case .readyToInstall(let ready):
            let version = ready.appcastItem?.displayVersionString ?? ""
            return version.isEmpty ? nil : version
        case .downloading(let download):
            if let expectedLength = download.expectedLength, expectedLength > 0 {
                let percentage = Double(download.progress) / Double(expectedLength) * 100
                return String(format: "%.0f%%", percentage)
            }
            return nil
        case .extracting(let extracting):
            return String(format: "%.0f%%", extracting.progress * 100)
        default:
            return nil
        }
    }

    /// The color to apply to the icon for the current update state.
    var iconColor: Color {
        switch state {
        case .idle:
            return .secondary
        case .permissionRequest:
            return AdeckHighlight.foreground
        case .checking:
            return .secondary
        case .updateAvailable, .readyToInstall:
            return AdeckHighlight.foreground
        case .downloading, .extracting, .installing:
            return .secondary
        case .notFound:
            return .secondary
        case .error:
            return .orange
        }
    }

    /// The background color for the update pill.
    var backgroundColor: Color {
        switch state {
        case .permissionRequest:
            return Color(nsColor: NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let base = AdeckHighlight.nsSolidFill(isDark: isDark)
                return base.blended(withFraction: 0.2, of: .black) ?? base
            })
        case .updateAvailable, .readyToInstall:
            return AdeckHighlight.solidFill
        case .notFound:
            return Color(nsColor: NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let base = AdeckHighlight.nsSolidFill(isDark: isDark)
                return base.blended(withFraction: 0.4, of: .black) ?? base
            })
        case .error:
            return .orange.opacity(0.2)
        default:
            return Color(nsColor: .controlBackgroundColor)
        }
    }

    /// The foreground (text) color for the update pill.
    var foregroundColor: Color {
        switch state {
        case .permissionRequest:
            return .white
        case .updateAvailable, .readyToInstall:
            return .white
        case .notFound:
            return .white
        case .error:
            return .orange
        default:
            return .primary
        }
    }
}

enum UpdateState: Equatable {
    case idle
    case permissionRequest(PermissionRequest)
    case checking(Checking)
    case updateAvailable(UpdateAvailable)
    case notFound(NotFound)
    case error(Error)
    case downloading(Downloading)
    case extracting(Extracting)
    case readyToInstall(ReadyToInstall)
    case installing(Installing)

    /// True if we're installing an update triggered manually.
    var shouldTerminateWithoutWarning: Bool {
        if case .installing(let installing) = self {
            return installing.appcastItem == nil
        } else {
            return false
        }
    }

    var isHidden: Bool {
        if case .idle = self { return true }
        if case .installing(let installing) = self {
            // Hide the update pill when installing is triggered by auto update.
            // There will be an alert when users check the updates themselves.
            return installing.appcastItem != nil
        }
        return false
    }

    /// This is true if we're in a state that can be force installed.
    var isInstallable: Bool {
        switch self {
        case .checking,
                .updateAvailable,
                .downloading,
                .extracting,
                .readyToInstall,
                .installing:
            return true

        default:
            return false
        }
    }

    var isCancellable: Bool {
        cancelAction != nil
    }

    func cancel() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UpdateHandoverCoordinator.shared.clearPendingRelaunch()
            }
        }
        cancelAction?()
    }

    /// Safely dismisses the update notification ("Remind Me Later" / banner close)
    /// without permanently skipping the update version.
    mutating func dismissBanner() {
        switch self {
        case .updateAvailable(let available):
            available.reply(.dismiss)
            self = .idle
        case .readyToInstall(let ready):
            ready.reply(.dismiss)
            self = .idle
        case .permissionRequest(let request):
            request.reply(SUUpdatePermissionResponse(
                automaticUpdateChecks: false,
                sendSystemProfile: false
            ))
            self = .idle
        case .notFound(let notFound):
            notFound.acknowledgement()
            self = .idle
        case .error(let err):
            err.dismiss()
            self = .idle
        default:
            break
        }
    }

    /// Permanently skips the currently offered update version in Sparkle.
    mutating func skip() {
        guard case .updateAvailable(let available) = self else { return }
        available.reply(.skip)
        self = .idle
    }

    private var cancelAction: (() -> Void)? {
        switch self {
        case .idle:
            nil
        case .permissionRequest:
            nil
        case .checking(let checking):
            checking.cancel
        case .updateAvailable(let available):
            { available.reply(.dismiss) }
        case .downloading(let downloading):
            downloading.cancel
        case .readyToInstall(let ready):
            { ready.reply(.dismiss) }
        case .notFound(let notFound):
            notFound.acknowledgement
        case .error(let err):
            err.dismiss
        case .extracting:
            nil
        case .installing:
            nil
        }
    }

    /// Confirms or accepts the current update state.
    /// - For available updates: begins downloading / installing
    /// - For ready-to-install: marks handover and proceeds with relaunch
    /// - For installing: suppress termination warnings and restart
    mutating func confirm() {
        switch self {
        case .updateAvailable(let available):
            let version = available.appcastItem.displayVersionString
            if available.stage == .installing, Thread.isMainThread {
                MainActor.assumeIsolated {
                    UpdateHandoverCoordinator.shared.markPendingRelaunch(
                        reason: .sparkleUpdate,
                        targetVersion: version
                    )
                }
            }
            available.reply(.install)
        case .readyToInstall(let ready):
            let version = ready.appcastItem?.displayVersionString
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    UpdateHandoverCoordinator.shared.markPendingRelaunch(
                        reason: .sparkleUpdate,
                        targetVersion: version
                    )
                }
            }
            ready.reply(.install)
        case .installing(let installing):
            let version = installing.appcastItem?.displayVersionString
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    UpdateHandoverCoordinator.shared.markPendingRelaunch(
                        reason: .sparkleUpdate,
                        targetVersion: version
                    )
                }
            }
            // Remove appcastItem so we can restart without any other alerts.
            var suppressTerminationWarnings = installing
            suppressTerminationWarnings.appcastItem = nil
            self = .installing(suppressTerminationWarnings)
            installing.retryTerminatingApplication()
        default:
            break
        }
    }

    static func == (lhs: UpdateState, rhs: UpdateState) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle):
            return true
        case (.permissionRequest, .permissionRequest):
            return true
        case (.checking, .checking):
            return true
        case (.updateAvailable(let lUpdate), .updateAvailable(let rUpdate)):
            return lUpdate.appcastItem.displayVersionString == rUpdate.appcastItem.displayVersionString
                && lUpdate.stage == rUpdate.stage
                && lUpdate.downloadedReleaseNotes == rUpdate.downloadedReleaseNotes
        case (.notFound, .notFound):
            return true
        case (.error(let lErr), .error(let rErr)):
            return lErr.error.localizedDescription == rErr.error.localizedDescription
        case (.downloading(let lDown), .downloading(let rDown)):
            return lDown.progress == rDown.progress && lDown.expectedLength == rDown.expectedLength
        case (.extracting(let lExt), .extracting(let rExt)):
            return lExt.progress == rExt.progress
        case (.readyToInstall(let lReady), .readyToInstall(let rReady)):
            return lReady.appcastItem?.displayVersionString == rReady.appcastItem?.displayVersionString
        case (.installing(let lhs), .installing(let rhs)):
            return lhs.appcastItem?.displayVersionString == rhs.appcastItem?.displayVersionString
        default:
            return false
        }
    }

    struct NotFound {
        let acknowledgement: () -> Void
    }

    struct PermissionRequest {
        let request: SPUUpdatePermissionRequest
        let reply: @Sendable (SUUpdatePermissionResponse) -> Void
    }

    struct Checking {
        let cancel: () -> Void
    }

    struct DownloadedReleaseNotes: Equatable {
        let text: String
        let mimeType: String?

        var isPlainText: Bool {
            guard let mimeType = mimeType?.lowercased() else { return false }
            return mimeType.contains("text/plain")
        }
    }

    enum ReleaseNotesContent: Equatable {
        case html(String)
        case plainText(String)
    }

    struct UpdateAvailable {
        let appcastItem: SUAppcastItem
        let reply: @Sendable (SPUUserUpdateChoice) -> Void
        var stage: SPUUserUpdateStage = .notDownloaded
        var userInitiated: Bool = false
        var downloadedReleaseNotes: DownloadedReleaseNotes? = nil
        var targetEdition: AppBuildEdition = CloudExtensionBootstrap.buildEdition

        var releaseNotes: ReleaseNotes? {
            let currentCommit = Bundle.main.infoDictionary?["GhosttyCommit"] as? String
            return ReleaseNotes(
                displayVersionString: appcastItem.displayVersionString,
                currentCommit: currentCommit,
                edition: targetEdition
            )
        }

        /// Best available release-notes content for rendering inside the update window:
        /// prefers Sparkle-downloaded external notes, falling back to embedded `<description>`.
        var releaseNotesContent: ReleaseNotesContent? {
            if let downloaded = downloadedReleaseNotes {
                let trimmed = downloaded.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return downloaded.isPlainText ? .plainText(trimmed) : .html(trimmed)
                }
            }

            if let embedded = appcastItem.itemDescription?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !embedded.isEmpty {
                let isPlain = appcastItem.itemDescriptionFormat?.lowercased() == "plain-text"
                return isPlain ? .plainText(embedded) : .html(embedded)
            }

            return nil
        }
    }

    enum ReleaseNotes {
        case commit(URL)
        case compareTip(URL)
        case tagged(URL)
        case nightly(URL)

        init?(
            displayVersionString: String,
            currentCommit: String?,
            edition: AppBuildEdition = CloudExtensionBootstrap.buildEdition
        ) {
            let version = displayVersionString
            let releaseRepository = "https://github.com/\(AdeckUpdateFeed.releaseRepository(for: edition))"

            // Check for semantic version (x.y.z)
            if let semver = Self.extractSemanticVersion(from: version) {
                if let url = URL(string: "\(releaseRepository)/releases/tag/v\(semver)") {
                    self = .tagged(url)
                    return
                }
            }

            // Fall back to git hash detection
            guard Self.extractGitHash(from: version) != nil else {
                return nil
            }
            guard let url = URL(string: "\(releaseRepository)/releases/tag/nightly") else { return nil }
            self = .nightly(url)
        }

        private static func extractSemanticVersion(from version: String) -> String? {
            let pattern = #"^\d+\.\d+\.\d+$"#
            if version.range(of: pattern, options: .regularExpression) != nil {
                return version
            }
            return nil
        }

        private static func extractGitHash(from version: String) -> String? {
            let pattern = #"[0-9a-f]{7,40}"#
            if let range = version.range(of: pattern, options: .regularExpression) {
                return String(version[range])
            }
            return nil
        }

        var url: URL {
            switch self {
            case .commit(let url): return url
            case .compareTip(let url): return url
            case .tagged(let url): return url
            case .nightly(let url): return url
            }
        }

        var label: String {
            switch self {
            case .commit: return String(localized: "View GitHub Commit")
            case .compareTip: return String(localized: "Changes Since This Tip Release")
            case .tagged: return String(localized: "View Release Notes")
            case .nightly: return String(localized: "View Release Notes")
            }
        }
    }

    struct Error {
        let error: any Swift.Error
        var feedURL: String? = nil
        var targetEdition: AppBuildEdition = CloudExtensionBootstrap.buildEdition
        let retry: () -> Void
        let dismiss: () -> Void

        var presentation: UpdateErrorPresentation {
            UpdateErrorPresentation(
                error: error,
                feedURL: feedURL,
                targetEdition: targetEdition
            )
        }
    }

    struct Downloading {
        let cancel: () -> Void
        let expectedLength: UInt64?
        let progress: UInt64
        var appcastItem: SUAppcastItem? = nil
    }

    struct Extracting {
        let progress: Double
        var appcastItem: SUAppcastItem? = nil
    }

    struct ReadyToInstall {
        let appcastItem: SUAppcastItem?
        let reply: @Sendable (SPUUserUpdateChoice) -> Void
        var targetEdition: AppBuildEdition = CloudExtensionBootstrap.buildEdition

        var releaseNotes: ReleaseNotes? {
            guard let appcastItem else { return nil }
            let currentCommit = Bundle.main.infoDictionary?["GhosttyCommit"] as? String
            return ReleaseNotes(
                displayVersionString: appcastItem.displayVersionString,
                currentCommit: currentCommit,
                edition: targetEdition
            )
        }
    }

    struct Installing {
        /// Non-nil if this state is triggered by auto update
        var appcastItem: SUAppcastItem?
        let retryTerminatingApplication: () -> Void
        var targetEdition: AppBuildEdition = CloudExtensionBootstrap.buildEdition

        var releaseNotes: ReleaseNotes? {
            guard let appcastItem else { return nil }
            let currentCommit = Bundle.main.infoDictionary?["GhosttyCommit"] as? String
            return ReleaseNotes(
                displayVersionString: appcastItem.displayVersionString,
                currentCommit: currentCommit,
                edition: targetEdition
            )
        }
    }
}

/// Structured, user-friendly presentation for Sparkle updater errors.
/// Extracts underlying network/HTTP/signature causes instead of displaying
/// Sparkle's generic English fallback string alone.
struct UpdateErrorPresentation: Equatable {
    enum Category: Equatable {
        case network
        case feedUnavailable
        case download
        case verification
        case generic
    }

    let category: Category
    let title: String
    let summary: String
    let technicalDetail: String
    let diagnosticCopyText: String
    let releasesURL: URL

    init(
        error: any Swift.Error,
        feedURL: String? = nil,
        targetEdition: AppBuildEdition = CloudExtensionBootstrap.buildEdition
    ) {
        let chain = Self.errorChain(from: error)
        let rootError = chain.first ?? (error as NSError)
        let category = Self.classify(chain: chain)
        self.category = category
        self.releasesURL = AdeckUpdateFeed.releasesPageURL(for: targetEdition)

        switch category {
        case .network:
            self.title = String(localized: "Unable to Reach Update Server")
            self.summary = String(localized: "Could not connect to the update server. Check your network connection or proxy settings and try again.")
        case .feedUnavailable:
            self.title = String(localized: "Update Feed Unavailable")
            self.summary = String(localized: "The release update feed could not be retrieved right now. The feed may not be published yet, or you can download the latest release directly from GitHub.")
        case .download:
            self.title = String(localized: "Update Download Failed")
            self.summary = String(localized: "Failed to download or extract the update package. Please retry or download the installer from GitHub Releases.")
        case .verification:
            self.title = String(localized: "Update Verification Failed")
            self.summary = String(localized: "The update package did not pass signature or integrity verification. Please retry or download the official installer from GitHub Releases.")
        case .generic:
            self.title = String(localized: "Update Check Failed")
            let raw = rootError.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty,
               !raw.lowercased().contains("an error occurred in retrieving update information") {
                self.summary = raw
            } else {
                self.summary = String(localized: "Could not retrieve update information right now. Please try again later or check GitHub Releases.")
            }
        }

        let detailLines = Self.buildTechnicalDetailLines(
            chain: chain,
            feedURL: feedURL
        )
        self.technicalDetail = detailLines.joined(separator: "\n")

        var copyLines: [String] = [
            "\(self.title)",
            self.summary,
            "Edition: \(targetEdition.rawValue)",
        ]
        if let current = UpdateVersionFormatting.currentVersionString {
            copyLines.append("Current Version: \(current)")
        }
        copyLines.append(contentsOf: detailLines)
        self.diagnosticCopyText = copyLines.joined(separator: "\n")
    }

    private static func errorChain(from error: any Swift.Error) -> [NSError] {
        var chain: [NSError] = []
        var current: NSError? = error as NSError
        for _ in 0..<5 {
            guard let err = current else { break }
            chain.append(err)
            current = err.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return chain
    }

    private static func classify(chain: [NSError]) -> Category {
        let networkCodes: Set<Int> = [
            NSURLErrorNotConnectedToInternet,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost,
            NSURLErrorDNSLookupFailed,
            NSURLErrorTimedOut,
            NSURLErrorSecureConnectionFailed,
            NSURLErrorServerCertificateUntrusted,
            NSURLErrorInternationalRoamingOff,
            NSURLErrorDataNotAllowed,
        ]
        for err in chain where err.domain == NSURLErrorDomain && networkCodes.contains(err.code) {
            return .network
        }

        for err in chain where err.domain == "SUSparkleErrorDomain" {
            switch err.code {
            case 3001, 3002, 4007, 4009:
                return .verification
            case 2002, 3000:
                return .download
            case 2000, 2001:
                return .feedUnavailable
            default:
                break
            }
        }

        let combinedText = chain
            .flatMap { err -> [String] in
                var parts = [err.localizedDescription]
                if let reason = err.userInfo[NSLocalizedFailureReasonErrorKey] as? String {
                    parts.append(reason)
                }
                return parts
            }
            .joined(separator: " ")
            .lowercased()

        if combinedText.contains("404")
            || combinedText.contains("not found")
            || combinedText.contains("appcast")
            || combinedText.contains("retrieving update information") {
            return .feedUnavailable
        }
        if combinedText.contains("signature") || combinedText.contains("verify") {
            return .verification
        }
        return .generic
    }

    private static func buildTechnicalDetailLines(
        chain: [NSError],
        feedURL: String?
    ) -> [String] {
        var lines: [String] = []
        if let feedURL, !feedURL.isEmpty {
            lines.append("Feed: \(feedURL)")
        }

        var seenMessages: Set<String> = []
        for err in chain {
            let reason = (err.userInfo[NSLocalizedFailureReasonErrorKey] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let desc = err.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = (reason?.isEmpty == false ? reason! : desc)
            let codeTag = "\(err.domain) #\(err.code)"
            if !message.isEmpty && seenMessages.insert(message).inserted {
                lines.append("\(message) (\(codeTag))")
            } else if seenMessages.isEmpty {
                lines.append(codeTag)
            }
        }
        return lines
    }
}
