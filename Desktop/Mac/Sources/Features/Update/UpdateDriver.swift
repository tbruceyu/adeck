import AdeckCore
import AdeckHUD
import Cocoa
import Sparkle

/// Implement the SPUUserDriver to modify our UpdateViewModel for custom presentation.
class UpdateDriver: NSObject, SPUUserDriver {
    let viewModel: UpdateViewModel
    let standard: SPUStandardUserDriver
    /// Keeps a freshly written `local-sparkle-feed.json` intact while cancelling
    /// a stale Sparkle session in order to start a new local upgrade check.
    var preserveLocalFeedRequestOnDismiss = false
    /// When `true`, the active Sparkle check targets the Official (Cloud) feed
    /// for an explicit user-confirmed Standalone -> Official edition upgrade.
    var pendingOfficialEditionUpgrade = false
    /// Keeps `pendingOfficialEditionUpgrade` intact while cancelling a prior
    /// Sparkle session right before starting the Official upgrade check.
    var preserveOfficialEditionUpgradeOnDismiss = false
    /// Effective edition targeted by the active update session.
    var activeTargetEdition: AppBuildEdition {
        pendingOfficialEditionUpgrade ? .official : CloudExtensionBootstrap.buildEdition
    }
    /// Tracks the appcast item for the active Sparkle update session so
    /// download, extraction, and ready-to-install stages retain version context.
    private var activeAppcastItem: SUAppcastItem?
    /// Tracks the most recent feed URL returned to Sparkle for diagnostic error reporting.
    var lastCheckedFeedURL: String?

    init(viewModel: UpdateViewModel, hostBundle: Bundle) {
        self.viewModel = viewModel
        self.standard = SPUStandardUserDriver(hostBundle: hostBundle, delegate: nil)
        super.init()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleTerminalWindowWillClose),
            name: TerminalWindow.terminalWillCloseNotification,
            object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleTerminalWindowWillClose() {
        // If we lost all unobtrusive titlebar targets and the update window is
        // not open, cancel the active update session so Sparkle isn't left
        // waiting without visible UI.
        //
        // We delay slightly so the closing window finishes ordering out.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
            guard let self else { return }
            let dialogVisible = MainActor.assumeIsolated {
                UpdateDialogWindowController.shared.isVisible
            }
            guard !hasUnobtrusiveTarget, !dialogVisible else { return }
            viewModel.state.cancel()
            viewModel.state = .idle
        }
    }

    private func presentDialogOnMain() {
        let model = viewModel
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UpdateDialogWindowController.shared.present(model: model)
            }
        } else {
            DispatchQueue.main.async {
                UpdateDialogWindowController.shared.present(model: model)
            }
        }
    }

    private func closeDialogOnMain() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UpdateDialogWindowController.shared.closeDialog()
            }
        } else {
            DispatchQueue.main.async {
                UpdateDialogWindowController.shared.closeDialog()
            }
        }
    }

    private static func makeOneShotChoiceReply(
        _ reply: @escaping @Sendable (SPUUserUpdateChoice) -> Void
    ) -> @Sendable (SPUUserUpdateChoice) -> Void {
        let lock = NSLock()
        var called = false
        return { choice in
            lock.lock()
            let shouldInvoke = !called
            called = true
            lock.unlock()
            guard shouldInvoke else { return }
            reply(choice)
        }
    }

    private static func makeOneShotPermissionReply(
        _ reply: @escaping @Sendable (SUUpdatePermissionResponse) -> Void
    ) -> @Sendable (SUUpdatePermissionResponse) -> Void {
        let lock = NSLock()
        var called = false
        return { response in
            lock.lock()
            let shouldInvoke = !called
            called = true
            lock.unlock()
            guard shouldInvoke else { return }
            reply(response)
        }
    }

    func show(_ request: SPUUpdatePermissionRequest,
              reply: @escaping @Sendable (SUUpdatePermissionResponse) -> Void) {
        let oneShotReply = Self.makeOneShotPermissionReply(reply)
        viewModel.state = .permissionRequest(.init(request: request, reply: { [weak viewModel] response in
            viewModel?.state = .idle
            oneShotReply(response)
        }))
        if !hasUnobtrusiveTarget {
            presentDialogOnMain()
        }
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        activeAppcastItem = nil
        viewModel.state = .checking(.init(cancel: cancellation))

        if !hasUnobtrusiveTarget {
            presentDialogOnMain()
        }
    }

    func showUpdateFound(with appcastItem: SUAppcastItem,
                         state: SPUUserUpdateState,
                         reply: @escaping @Sendable (SPUUserUpdateChoice) -> Void) {
        activeAppcastItem = appcastItem
        let oneShotReply = Self.makeOneShotChoiceReply(reply)
        viewModel.state = .updateAvailable(.init(
            appcastItem: appcastItem,
            reply: oneShotReply,
            stage: state.stage,
            userInitiated: state.userInitiated,
            targetEdition: activeTargetEdition
        ))
        if AdeckUpdateFeed.shouldAutoConfirmLocalOverride() {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak viewModel] in
                viewModel?.state.confirm()
            }
            return
        }
        // Only open the update window immediately when the user explicitly
        // initiated the check or when no terminal window can host the titlebar pill.
        // Background update checks surface unobtrusively via the titlebar pill.
        if state.userInitiated || !hasUnobtrusiveTarget {
            presentDialogOnMain()
        }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        guard let text = Self.decodeReleaseNotesText(from: downloadData) else {
            return
        }
        let downloaded = UpdateState.DownloadedReleaseNotes(
            text: text,
            mimeType: downloadData.mimeType
        )
        if case var .updateAvailable(available) = viewModel.state {
            available.downloadedReleaseNotes = downloaded
            viewModel.state = .updateAvailable(available)
        }
    }

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {
        // Keep showing any embedded appcast description or GitHub release link fallback.
    }

    private static func decodeReleaseNotesText(from downloadData: SPUDownloadData) -> String? {
        if let encodingName = downloadData.textEncodingName {
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(encodingName as CFString)
            if cfEncoding != kCFStringEncodingInvalidId {
                let nsEncoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
                if let decoded = String(data: downloadData.data, encoding: String.Encoding(rawValue: nsEncoding)) {
                    return decoded
                }
            }
        }
        return String(data: downloadData.data, encoding: .utf8)
            ?? String(data: downloadData.data, encoding: .isoLatin1)
    }

    func showUpdateNotFoundWithError(_ error: any Error,
                                     acknowledgement: @escaping () -> Void) {
        activeAppcastItem = nil
        if !preserveLocalFeedRequestOnDismiss {
            AdeckUpdateFeed.clearLocalFeedRequest()
        }
        if !preserveOfficialEditionUpgradeOnDismiss {
            pendingOfficialEditionUpgrade = false
        }
        viewModel.state = .notFound(.init(acknowledgement: acknowledgement))
        presentDialogOnMain()
    }

    func showUpdaterError(_ error: any Error,
                          acknowledgement: @escaping () -> Void) {
        activeAppcastItem = nil
        let retryOfficialUpgrade = pendingOfficialEditionUpgrade
        let failedEdition = activeTargetEdition
        let failedFeedURL = lastCheckedFeedURL ?? AdeckUpdateFeed.feedURL(for: failedEdition)
        if !preserveLocalFeedRequestOnDismiss {
            AdeckUpdateFeed.clearLocalFeedRequest()
        }
        if !preserveOfficialEditionUpgradeOnDismiss {
            pendingOfficialEditionUpgrade = false
        }
        Self.clearPendingSparkleRelaunchSync()
        viewModel.state = .error(.init(
            error: error,
            feedURL: failedFeedURL,
            targetEdition: failedEdition,
            retry: { [weak self, weak viewModel] in
                viewModel?.state = .idle
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    guard let delegate = NSApp.delegate as? AppDelegate else { return }
                    if retryOfficialUpgrade {
                        delegate.updateController.upgradeStandaloneToOfficial(skipConfirmation: true)
                    } else {
                        delegate.checkForUpdates(self)
                    }
                }
            },
            dismiss: {
                acknowledgement()
            }))
        presentDialogOnMain()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        viewModel.state = .downloading(.init(
            cancel: cancellation,
            expectedLength: nil,
            progress: 0,
            appcastItem: activeAppcastItem))

        if !hasUnobtrusiveTarget {
            presentDialogOnMain()
        }
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        guard case let .downloading(downloading) = viewModel.state else {
            return
        }

        viewModel.state = .downloading(.init(
            cancel: downloading.cancel,
            expectedLength: expectedContentLength,
            progress: 0,
            appcastItem: downloading.appcastItem ?? activeAppcastItem))
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        guard case let .downloading(downloading) = viewModel.state else {
            return
        }

        viewModel.state = .downloading(.init(
            cancel: downloading.cancel,
            expectedLength: downloading.expectedLength,
            progress: downloading.progress + length,
            appcastItem: downloading.appcastItem ?? activeAppcastItem))
    }

    func showDownloadDidStartExtractingUpdate() {
        viewModel.state = .extracting(.init(
            progress: 0,
            appcastItem: activeAppcastItem))
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        viewModel.state = .extracting(.init(
            progress: progress,
            appcastItem: activeAppcastItem))
    }

    func showReady(toInstallAndRelaunch reply: @escaping @Sendable (SPUUserUpdateChoice) -> Void) {
        let oneShotReply = Self.makeOneShotChoiceReply(reply)
        if AdeckUpdateFeed.shouldAutoConfirmLocalOverride() {
            Self.markPendingSparkleRelaunchSync(targetVersion: activeAppcastItem?.displayVersionString)
            oneShotReply(.install)
            return
        }

        let item = activeAppcastItem
        let edition = activeTargetEdition
        viewModel.state = .readyToInstall(.init(
            appcastItem: item,
            reply: { choice in
                if choice == .install {
                    Self.markPendingSparkleRelaunchSync(targetVersion: item?.displayVersionString)
                } else {
                    Self.clearPendingSparkleRelaunchSync()
                }
                oneShotReply(choice)
            },
            targetEdition: edition
        ))

        let dialogVisible = MainActor.assumeIsolated {
            UpdateDialogWindowController.shared.isVisible
        }
        if dialogVisible || !hasUnobtrusiveTarget {
            presentDialogOnMain()
        }
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        Self.markPendingSparkleRelaunchSync(targetVersion: activeAppcastItem?.displayVersionString)
        viewModel.state = .installing(.init(
            appcastItem: nil,
            retryTerminatingApplication: retryTerminatingApplication,
        ))

        let dialogVisible = MainActor.assumeIsolated {
            UpdateDialogWindowController.shared.isVisible
        }
        if dialogVisible || !hasUnobtrusiveTarget {
            presentDialogOnMain()
        }
    }

    private static func markPendingSparkleRelaunchSync(targetVersion: String?) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UpdateHandoverCoordinator.shared.markPendingRelaunch(
                    reason: .sparkleUpdate,
                    targetVersion: targetVersion
                )
            }
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    UpdateHandoverCoordinator.shared.markPendingRelaunch(
                        reason: .sparkleUpdate,
                        targetVersion: targetVersion
                    )
                }
            }
        }
    }

    private static func clearPendingSparkleRelaunchSync() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UpdateHandoverCoordinator.shared.clearPendingRelaunch()
            }
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    UpdateHandoverCoordinator.shared.clearPendingRelaunch()
                }
            }
        }
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        activeAppcastItem = nil
        pendingOfficialEditionUpgrade = false
        preserveOfficialEditionUpgradeOnDismiss = false
        AdeckUpdateFeed.clearLocalFeedRequest()
        closeDialogOnMain()
        standard.showUpdateInstalledAndRelaunched(relaunched, acknowledgement: acknowledgement)
        viewModel.state = .idle
    }

    func showUpdateInFocus() {
        presentDialogOnMain()
    }

    func dismissUpdateInstallation() {
        activeAppcastItem = nil
        if !preserveLocalFeedRequestOnDismiss {
            AdeckUpdateFeed.clearLocalFeedRequest()
        }
        if !preserveOfficialEditionUpgradeOnDismiss {
            pendingOfficialEditionUpgrade = false
        }
        Self.clearPendingSparkleRelaunchSync()
        closeDialogOnMain()
        viewModel.state = .idle
        standard.dismissUpdateInstallation()
    }

    // MARK: No-Window Fallback

    /// True if there is a target that can render our unobtrusive update checker.
    var hasUnobtrusiveTarget: Bool {
        NSApp.windows.contains { window in
            window is TerminalWindow && window.isVisible
        }
    }
}
