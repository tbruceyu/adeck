import AdeckCore
import AdeckHUD
import Cocoa
import Combine
import Sparkle
import SwiftUI

/// Keyboard shortcuts advertised by the titlebar update pill.
/// Only active while an update state is visible so terminal bindings are untouched when idle.
enum UpdateShortcutAction: Equatable {
    case openDialog
    case dismissBanner

    private static let relevantModifiers: NSEvent.ModifierFlags = [
        .command,
        .control,
        .option,
        .shift,
    ]
    /// Virtual key code for ANSI `U` on macOS keyboards.
    private static let uKeyCode: UInt16 = 32

    static func match(event: NSEvent) -> UpdateShortcutAction? {
        guard event.type == .keyDown else { return nil }
        return match(
            modifiers: event.modifierFlags,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            keyCode: event.keyCode
        )
    }

    static func match(
        modifiers: NSEvent.ModifierFlags,
        charactersIgnoringModifiers: String?,
        keyCode: UInt16
    ) -> UpdateShortcutAction? {
        let flags = modifiers.intersection(relevantModifiers)
        guard flags == .command || flags == [.option, .shift] else {
            return nil
        }
        guard isUKey(charactersIgnoringModifiers: charactersIgnoringModifiers, keyCode: keyCode) else {
            return nil
        }
        return flags == .command ? .openDialog : .dismissBanner
    }

    private static func isUKey(charactersIgnoringModifiers: String?, keyCode: UInt16) -> Bool {
        if let reported = charactersIgnoringModifiers,
           reported.count == 1,
           let ch = reported.first,
           ch.isASCII,
           ch.isLetter {
            return ch.lowercased() == "u"
        }
        if let ascii = KeyboardLayout.asciiCapableCharacter(forKeyCode: keyCode),
           ascii.isASCII,
           ascii.isLetter {
            return ascii.lowercased() == "u"
        }
        return keyCode == uKeyCode
    }
}

/// Standard controller for managing Sparkle updates in Ghostty.
///
/// This controller wraps SPUStandardUpdaterController to provide a simpler interface
/// for managing updates with Ghostty's custom driver and delegate. It handles
/// initialization, starting the updater, and provides the check for updates action.
class UpdateController {
    private(set) var updater: SPUUpdater
    private let userDriver: UpdateDriver
    private var localUpgradeObserver: (any NSObjectProtocol)?
    private var pendingCheckRetryToken = UUID()

    deinit {
        if let localUpgradeObserver {
            DistributedNotificationCenter.default().removeObserver(localUpgradeObserver)
        }
    }

    var viewModel: UpdateViewModel {
        userDriver.viewModel
    }

    /// True if we're installing an update triggered manually.
    var shouldTerminateWithoutWarning: Bool {
        viewModel.state.shouldTerminateWithoutWarning
    }

    /// Homebrew owns upgrades for cask installations, so Sparkle must not
    /// race the package manager or replace its managed bundle.
    var isHomebrewInstall: Bool {
        let path = Bundle.main.bundlePath.lowercased()
        return path.contains("/caskroom/") || path.contains("/homebrew/")
    }

    /// Initialize a new update controller.
    init() {
        let hostBundle = Bundle.main
        self.userDriver = UpdateDriver(
            viewModel: .init(),
            hostBundle: hostBundle)
        self.updater = SPUUpdater(
            hostBundle: hostBundle,
            applicationBundle: hostBundle,
            userDriver: userDriver,
            delegate: userDriver
        )
    }

    /// Start the updater.
    ///
    /// This must be called before the updater can check for updates. If starting fails,
    /// the error will be shown to the user.
    func startUpdater(deferAutomaticChecks: Bool = false) {
        #if DEBUG
        updater.automaticallyChecksForUpdates = false
        updater.automaticallyDownloadsUpdates = false
        #else
        if isHomebrewInstall || deferAutomaticChecks {
            updater.automaticallyChecksForUpdates = false
            updater.automaticallyDownloadsUpdates = false
        }
        #endif

        do {
            try updater.start()
            observeLocalUpgradeRequests()
        } catch {
            userDriver.viewModel.state = .error(.init(
                error: error,
                retry: { [weak self] in
                    self?.userDriver.viewModel.state = .idle
                    self?.startUpdater()
                },
                dismiss: { [weak self] in
                    self?.userDriver.viewModel.state = .idle
                }
            ))
        }
    }

    /// Handles `⌘U` (open update window) and `⌥⇧U` (dismiss banner) while an
    /// update state is visible. Returns `true` when the key event was consumed.
    @MainActor
    func handleShortcut(_ event: NSEvent) -> Bool {
        guard !viewModel.state.isHidden else { return false }
        guard let action = UpdateShortcutAction.match(event: event) else { return false }

        switch action {
        case .openDialog:
            if case .notFound(let notFound) = viewModel.state {
                viewModel.state = .idle
                notFound.acknowledgement()
                UpdateDialogWindowController.shared.closeDialog()
                return true
            }
            UpdateDialogWindowController.shared.present(model: viewModel)
            return true

        case .dismissBanner:
            guard viewModel.pillAllowsDismiss else { return false }
            viewModel.state.dismissBanner()
            UpdateDialogWindowController.shared.closeDialog()
            return true
        }
    }

    /// Check for updates.
    ///
    /// This is typically connected to a menu item action.
    func checkForUpdates() {
        // If we're already idle, then just check for updates immediately.
        if viewModel.state == .idle {
            updater.checkForUpdates()
            return
        }

        // If an update prompt or active download/extraction is already in flight,
        // focus the update window instead of tearing down and restarting the session.
        switch viewModel.state {
        case .updateAvailable,
                .readyToInstall,
                .downloading,
                .extracting,
                .permissionRequest,
                .checking:
            MainActor.assumeIsolated {
                UpdateDialogWindowController.shared.present(model: viewModel)
            }
            return
        default:
            break
        }

        if case let .installing(installing) = viewModel.state {
            // If the update is already installed, we can't actually
            // cancel it, and SPUUpdater.checkForUpdates will simply fail,
            // so we just show an alert to remind the user to restart.
            let alert = NSAlert()
            alert.alertStyle = .informational
            let accessoryView = NSHostingView(
                rootView: InstallingAccessoryView(installing: installing)
                    .frame(width: 228, alignment: .leading)
            )
            accessoryView.frame = .init(origin: .zero, size: accessoryView.fittingSize)
            alert.accessoryView = accessoryView
            alert.addButton(withTitle: String(localized: "Restart Now"))
            alert.addButton(withTitle: String(localized: "Restart Later"))
                .keyEquivalent = .init([KeyboardShortcut(.escape).key.character])
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                viewModel.state.confirm()
            default:
                break
            }
            return
        }

        // If we're in a terminal state (e.g. `.notFound` or `.error`), cancel it
        // and wait for Sparkle to finish tearing down the previous session before
        // starting a new check, otherwise `SPUUpdater.checkForUpdates()` drops it.
        viewModel.state.cancel()
        scheduleCheckForUpdatesWhenReady(
            preservingLocalFeed: false,
            preservingOfficialEditionUpgrade: false,
            remainingAttempts: 50
        )
    }

    /// Explicitly upgrades a Standalone build to Adeck Official (Cloud).
    /// Officially Developer ID-signed Release Standalone builds upgrade in place
    /// via Sparkle (preserving local settings, TCC permissions, and active sessions);
    /// self-built, Debug, or Homebrew installations fall back to opening the
    /// Official GitHub Releases page.
    func upgradeStandaloneToOfficial(skipConfirmation: Bool = false) {
        guard CloudExtensionBootstrap.buildEdition == .standalone else { return }

        #if DEBUG
        let isDebugBuild = true
        #else
        let isDebugBuild = false
        #endif

        let canUpgradeInPlace = AdeckUpdateFeed.canUpgradeInPlaceToOfficial(
            edition: CloudExtensionBootstrap.buildEdition,
            isDebugBuild: isDebugBuild,
            isHomebrewInstall: isHomebrewInstall,
            signingTeamIdentifier: AdeckUpdateFeed.bundleSigningTeamIdentifier()
        )

        guard canUpgradeInPlace else {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = String(localized: "Download Adeck Official")
            alert.informativeText = String(
                localized: "In-place Sparkle upgrades to Adeck Official are available for officially signed Release Standalone builds. Open the Adeck Official release page to download the installer manually?"
            )
            alert.addButton(withTitle: String(localized: "Open Releases"))
            alert.addButton(withTitle: String(localized: "Cancel"))
                .keyEquivalent = .init([KeyboardShortcut(.escape).key.character])
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(AdeckUpdateFeed.officialDownloadURL)
            }
            return
        }

        if !skipConfirmation {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = String(localized: "Upgrade to Adeck Official?")
            alert.informativeText = String(
                localized: "This replaces Adeck Standalone with Adeck Official (including Adeck Cloud sync and hosted relay). Your local configuration, permissions, and active terminal sessions will be preserved across restart."
            )
            alert.addButton(withTitle: String(localized: "Upgrade Now"))
            alert.addButton(withTitle: String(localized: "Cancel"))
                .keyEquivalent = .init([KeyboardShortcut(.escape).key.character])
            guard alert.runModal() == .alertFirstButtonReturn else {
                return
            }
        }

        if case .installing = viewModel.state {
            checkForUpdates()
            return
        }

        if viewModel.state == .idle && !updater.sessionInProgress {
            userDriver.pendingOfficialEditionUpgrade = true
            updater.checkForUpdates()
            return
        }

        userDriver.pendingOfficialEditionUpgrade = true
        userDriver.preserveOfficialEditionUpgradeOnDismiss = true
        viewModel.state.cancel()
        scheduleCheckForUpdatesWhenReady(
            preservingLocalFeed: false,
            preservingOfficialEditionUpgrade: true,
            remainingAttempts: 50
        )
    }

    /// Trigger a check for a freshly written local loopback Sparkle feed.
    /// Preserves `local-sparkle-feed.json` while cancelling any prior update
    /// session so the new request is not wiped out by `dismissUpdateInstallation()`.
    private func checkForLocalUpgrade() {
        if viewModel.state == .idle && !updater.sessionInProgress {
            updater.checkForUpdates()
            return
        }

        if case .installing = viewModel.state {
            // An update is already staged for install; trigger its confirmation path.
            checkForUpdates()
            return
        }

        userDriver.preserveLocalFeedRequestOnDismiss = true
        viewModel.state.cancel()
        scheduleCheckForUpdatesWhenReady(
            preservingLocalFeed: true,
            preservingOfficialEditionUpgrade: false,
            remainingAttempts: 50
        )
    }

    private func scheduleCheckForUpdatesWhenReady(
        preservingLocalFeed: Bool,
        preservingOfficialEditionUpgrade: Bool,
        remainingAttempts: Int
    ) {
        let token = UUID()
        pendingCheckRetryToken = token
        pollCheckForUpdates(
            token: token,
            preservingLocalFeed: preservingLocalFeed,
            preservingOfficialEditionUpgrade: preservingOfficialEditionUpgrade,
            remainingAttempts: remainingAttempts
        )
    }

    private func pollCheckForUpdates(
        token: UUID,
        preservingLocalFeed: Bool,
        preservingOfficialEditionUpgrade: Bool,
        remainingAttempts: Int
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
            guard let self, self.pendingCheckRetryToken == token else { return }
            let ready = !self.updater.sessionInProgress && self.viewModel.state == .idle
            if ready || remainingAttempts <= 1 {
                if preservingLocalFeed {
                    self.userDriver.preserveLocalFeedRequestOnDismiss = false
                }
                if preservingOfficialEditionUpgrade {
                    self.userDriver.preserveOfficialEditionUpgradeOnDismiss = false
                }
                self.updater.checkForUpdates()
                return
            }
            self.pollCheckForUpdates(
                token: token,
                preservingLocalFeed: preservingLocalFeed,
                preservingOfficialEditionUpgrade: preservingOfficialEditionUpgrade,
                remainingAttempts: remainingAttempts - 1
            )
        }
    }

    /// Listens for loopback-only local Sparkle upgrade triggers posted by
    /// `Desktop/Mac/dist/upgrade_local_release.sh`.
    private func observeLocalUpgradeRequests() {
        guard localUpgradeObserver == nil else { return }
        localUpgradeObserver = DistributedNotificationCenter.default().addObserver(
            forName: AdeckUpdateFeed.localUpgradeNotificationName(),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, AdeckUpdateFeed.localFeedRequest() != nil else { return }
            self.checkForLocalUpgrade()
        }
    }
}

private struct InstallingAccessoryView: View {
    let installing: UpdateState.Installing

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Restart Required")
                    .font(.system(size: 13, weight: .semibold))

                Text("The update is ready. Please restart the application to complete the installation.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let handoverMessage = UpdateHandoverCoordinator.shared.activeWorkHandoverMessage() {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(AdeckHighlight.foreground)
                            .padding(.top, 1)
                        Text(handoverMessage)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                }

                if let item = installing.appcastItem, let releaseNotesURL = installing.releaseNotes?.url {
                    VStack(alignment: .leading, spacing: 4) {
                        Link(destination: releaseNotesURL) {
                            HStack(spacing: 6) {
                                Text("Version:")
                                    .foregroundColor(.secondary)
                                    .frame(width: 60, alignment: .trailing)
                                Text(item.displayVersionString)
                            }
                            .font(.system(size: 11))
                        }

                        if let date = item.date {
                            HStack(spacing: 6) {
                                Text("Released:")
                                    .foregroundColor(.secondary)
                                    .frame(width: 60, alignment: .trailing)
                                Text(date.formatted(date: .abbreviated, time: .omitted))
                            }
                            .font(.system(size: 11))
                        }
                    }
                    .textSelection(.enabled)
                }
            }
        }
    }
}
