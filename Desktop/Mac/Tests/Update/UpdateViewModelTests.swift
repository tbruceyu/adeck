import AdeckCore
import Testing
import Foundation
import SwiftUI
import Sparkle
@testable import Adeck

struct UpdateViewModelTests {
    // MARK: - Text Formatting Tests

    @Test func testIdleText() {
        let viewModel = UpdateViewModel()
        viewModel.state = .idle
        #expect(viewModel.text == "")
    }

    @Test func testPermissionRequestText() {
        let viewModel = UpdateViewModel()
        let request = SPUUpdatePermissionRequest(systemProfile: [])
        viewModel.state = .permissionRequest(.init(request: request, reply: { _ in }))
        #expect(viewModel.text == "Enable automatic updates?")
    }

    @Test func testCheckingText() {
        let viewModel = UpdateViewModel()
        viewModel.state = .checking(.init(cancel: {}))
        #expect(viewModel.text == "Checking for updates…")
    }

    @Test func testDownloadingTextWithKnownLength() {
        let viewModel = UpdateViewModel()
        viewModel.state = .downloading(.init(cancel: {}, expectedLength: 1000, progress: 500))
        #expect(viewModel.text == "Downloading: 50%")
    }

    @Test func testDownloadingTextWithUnknownLength() {
        let viewModel = UpdateViewModel()
        viewModel.state = .downloading(.init(cancel: {}, expectedLength: nil, progress: 500))
        #expect(viewModel.text == "Downloading…")
    }

    @Test func testDownloadingTextWithZeroExpectedLength() {
        let viewModel = UpdateViewModel()
        viewModel.state = .downloading(.init(cancel: {}, expectedLength: 0, progress: 500))
        #expect(viewModel.text == "Downloading…")
    }

    @Test func testExtractingText() {
        let viewModel = UpdateViewModel()
        viewModel.state = .extracting(.init(progress: 0.75))
        #expect(viewModel.text == "Preparing: 75%")
    }

    @Test func testInstallingText() {
        let viewModel = UpdateViewModel()
        viewModel.state = .installing(.init(retryTerminatingApplication: {}))
        #expect(viewModel.text == "Installing…")
        viewModel.state = .installing(.init(appcastItem: .empty(), retryTerminatingApplication: {}))
        #expect(viewModel.text == "Restart to Complete Update")
    }

    @Test func testNotFoundText() {
        let viewModel = UpdateViewModel()
        viewModel.state = .notFound(.init(acknowledgement: {}))
        #expect(viewModel.text == "You're up to date")
    }

    @Test func testErrorText() {
        let viewModel = UpdateViewModel()
        let error = NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Network error"])
        viewModel.state = .error(.init(error: error, retry: {}, dismiss: {}))
        #expect(viewModel.text == "Network error")
        #expect(viewModel.pillPrimaryTitle == "Update Failed")
    }

    @Test func testUpdateErrorPresentationClassifiesNetworkFeedDownloadAndVerification() {
        let offline = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorNotConnectedToInternet,
            userInfo: [NSLocalizedDescriptionKey: "The Internet connection appears to be offline."]
        )
        let wrappedOffline = NSError(
            domain: "SUSparkleErrorDomain",
            code: 2001,
            userInfo: [
                NSLocalizedDescriptionKey: "An error occurred in retrieving update information. Please try again later.",
                NSUnderlyingErrorKey: offline,
            ]
        )
        let networkPresentation = UpdateErrorPresentation(
            error: wrappedOffline,
            feedURL: AdeckUpdateFeed.feedURL(for: .standalone),
            targetEdition: .standalone
        )
        #expect(networkPresentation.category == .network)
        #expect(networkPresentation.technicalDetail.contains("adeck-standalone/releases/download/appcast/appcast.xml"))
        #expect(networkPresentation.releasesURL.absoluteString == "https://github.com/tbruceyu/adeck-standalone/releases")

        let appcast404 = NSError(
            domain: "SUSparkleErrorDomain",
            code: 2001,
            userInfo: [
                NSLocalizedDescriptionKey: "An error occurred in retrieving update information. Please try again later.",
                NSLocalizedFailureReasonErrorKey: "HTTP 404 Not Found",
            ]
        )
        let feedPresentation = UpdateErrorPresentation(
            error: appcast404,
            feedURL: AdeckUpdateFeed.feedURL(for: .official),
            targetEdition: .official
        )
        #expect(feedPresentation.category == .feedUnavailable)
        #expect(feedPresentation.technicalDetail.contains("HTTP 404 Not Found"))
        #expect(feedPresentation.diagnosticCopyText.contains("Feed: https://github.com/tbruceyu/adeck/releases/download/appcast/appcast.xml"))

        let sigError = NSError(
            domain: "SUSparkleErrorDomain",
            code: 3001,
            userInfo: [NSLocalizedDescriptionKey: "Invalid signature"]
        )
        #expect(UpdateErrorPresentation(error: sigError).category == .verification)

        let dlError = NSError(
            domain: "SUSparkleErrorDomain",
            code: 2002,
            userInfo: [NSLocalizedDescriptionKey: "Download interrupted"]
        )
        #expect(UpdateErrorPresentation(error: dlError).category == .download)
    }

    // MARK: - Max Width Text Tests

    @Test func testMaxWidthTextForDownloading() {
        let viewModel = UpdateViewModel()
        viewModel.state = .downloading(.init(cancel: {}, expectedLength: 1000, progress: 50))
        #expect(viewModel.maxWidthText == "Downloading: 100%")
    }

    @Test func testMaxWidthTextForExtracting() {
        let viewModel = UpdateViewModel()
        viewModel.state = .extracting(.init(progress: 0.5))
        #expect(viewModel.maxWidthText == "Preparing: 100%")
    }

    @Test func testMaxWidthTextForNonProgressState() {
        let viewModel = UpdateViewModel()
        viewModel.state = .checking(.init(cancel: {}))
        #expect(viewModel.maxWidthText == viewModel.text)
    }

    // MARK: - Otty Titlebar Pill Display Tests

    @Test func testPillPrimaryTitleForUpdateAvailableAndReady() {
        let viewModel = UpdateViewModel()
        let item = SUAppcastItem.empty()
        item.setValue("1.6.5", forKey: "_displayVersionString")

        viewModel.state = .updateAvailable(.init(appcastItem: item, reply: { _ in }))
        #expect(viewModel.pillPrimaryTitle == "Update 1.6.5")
        #expect(viewModel.pillShowsPrimaryShortcut == true)
        #expect(viewModel.pillAllowsDismiss == true)

        viewModel.state = .readyToInstall(.init(appcastItem: item, reply: { _ in }))
        #expect(viewModel.pillPrimaryTitle == "Restart 1.6.5")
        #expect(viewModel.pillShowsPrimaryShortcut == true)
        #expect(viewModel.pillAllowsDismiss == true)
    }

    @Test func testPillDisallowsQuickDismissDuringActiveTransferStates() {
        let viewModel = UpdateViewModel()

        viewModel.state = .downloading(.init(cancel: {}, expectedLength: 1000, progress: 250))
        #expect(viewModel.pillShowsPrimaryShortcut == true)
        #expect(viewModel.pillAllowsDismiss == false)

        viewModel.state = .extracting(.init(progress: 0.4))
        #expect(viewModel.pillShowsPrimaryShortcut == true)
        #expect(viewModel.pillAllowsDismiss == false)

        viewModel.state = .installing(.init(retryTerminatingApplication: {}))
        #expect(viewModel.pillShowsPrimaryShortcut == false)
        #expect(viewModel.pillAllowsDismiss == false)

        viewModel.state = .notFound(.init(acknowledgement: {}))
        #expect(viewModel.pillShowsPrimaryShortcut == false)
        #expect(viewModel.pillAllowsDismiss == true)
    }

    // MARK: - Shortcut & Version Formatting Tests

    @Test func testUpdateShortcutActionMatching() {
        #expect(
            UpdateShortcutAction.match(
                modifiers: .command,
                charactersIgnoringModifiers: "u",
                keyCode: 32
            ) == .openDialog
        )
        #expect(
            UpdateShortcutAction.match(
                modifiers: [.option, .shift],
                charactersIgnoringModifiers: "U",
                keyCode: 32
            ) == .dismissBanner
        )
        // Non-Latin IME layout fallback via ANSI keyCode 32.
        #expect(
            UpdateShortcutAction.match(
                modifiers: [.option, .shift],
                charactersIgnoringModifiers: "¨",
                keyCode: 32
            ) == .dismissBanner
        )
        // Unrelated modifiers or keys must never match.
        #expect(
            UpdateShortcutAction.match(
                modifiers: [.command, .shift],
                charactersIgnoringModifiers: "u",
                keyCode: 32
            ) == nil
        )
        #expect(
            UpdateShortcutAction.match(
                modifiers: [],
                charactersIgnoringModifiers: "u",
                keyCode: 32
            ) == nil
        )
        #expect(
            UpdateShortcutAction.match(
                modifiers: .command,
                charactersIgnoringModifiers: "c",
                keyCode: 8
            ) == nil
        )
    }

    @Test func testVersionComparisonOmitsBuildWhenMarketingVersionsDiffer() {
        let distinct = UpdateVersionFormatting.comparisonVersions(
            targetShort: "1.6.5",
            targetBuild: "165",
            currentShort: "1.6.2",
            currentBuild: "162"
        )
        #expect(distinct.target == "1.6.5")
        #expect(distinct.current == "1.6.2")

        let sameShort = UpdateVersionFormatting.comparisonVersions(
            targetShort: "0.2.6",
            targetBuild: "43",
            currentShort: "0.2.6",
            currentBuild: "42"
        )
        #expect(sameShort.target == "0.2.6 (43)")
        #expect(sameShort.current == "0.2.6 (42)")
    }

    @Test func testReleaseNotesHTMLBuilderSecurityAndWrapping() throws {
        let httpsURL = try #require(URL(string: "https://github.com/tbruceyu/adeck"))
        let httpURL = try #require(URL(string: "http://127.0.0.1:8080/release-notes.html"))
        let jsURL = try #require(URL(string: "javascript:alert(1)"))
        let fileURL = try #require(URL(string: "file:///etc/passwd"))

        #expect(UpdateReleaseNotesHTMLBuilder.shouldOpenExternally(httpsURL))
        #expect(UpdateReleaseNotesHTMLBuilder.shouldOpenExternally(httpURL))
        #expect(!UpdateReleaseNotesHTMLBuilder.shouldOpenExternally(jsURL))
        #expect(!UpdateReleaseNotesHTMLBuilder.shouldOpenExternally(fileURL))

        let wrappedPlain = UpdateReleaseNotesHTMLBuilder.wrapPlainText("Use <cmd> & \"args\"", isDark: true)
        #expect(wrappedPlain.contains("&lt;cmd&gt; &amp; &quot;args&quot;"))
        #expect(wrappedPlain.contains("color-scheme: dark"))

        let wrappedHTML = UpdateReleaseNotesHTMLBuilder.wrapHTML(
            "<html><head><title>Notes</title></head><body><p>Hello</p></body></html>",
            isDark: false
        )
        #expect(wrappedHTML.contains("<style>"))
        #expect(wrappedHTML.contains("color-scheme: light"))
        #expect(wrappedHTML.contains("<p>Hello</p>"))
    }

    @Test func testUpdateWindowSizeClampsWithinDisplayVisibleFrame() {
        let laptopFrame = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let normal = UpdateDialogWindowController.clampedContentSize(
            NSSize(width: 520, height: 460),
            minSize: NSSize(width: 440, height: 340),
            maxSize: NSSize(width: 760, height: 760),
            visibleFrame: laptopFrame
        )
        #expect(normal == NSSize(width: 520, height: 460))

        // Oversized desired height is clamped to 72% of the visible display height.
        let oversized = UpdateDialogWindowController.clampedContentSize(
            NSSize(width: 520, height: 1400),
            minSize: NSSize(width: 440, height: 340),
            maxSize: NSSize(width: 760, height: 760),
            visibleFrame: laptopFrame
        )
        #expect(oversized.height == 630)
        #expect(oversized.height < laptopFrame.height)
    }

    @Test func testUpdateDialogFramesStrictlyInsideHostWindowAndPinsOnTop() {
        let display = NSRect(x: 0, y: 0, width: 1728, height: 1080)
        let host = NSRect(x: 120, y: 140, width: 960, height: 680)
        let frame = UpdateDialogWindowController.inWindowFrame(
            desiredContentSize: NSSize(width: 520, height: 460),
            minSize: NSSize(width: 440, height: 340),
            maxSize: NSSize(width: 760, height: 760),
            hostFrame: host,
            hostTopInset: 38,
            visibleFrame: display,
            preserveOrigin: false,
            currentFrame: nil
        )
        #expect(frame.minX >= host.minX + 16)
        #expect(frame.maxX <= host.maxX - 16)
        #expect(frame.minY >= host.minY + 16)
        #expect(frame.maxY <= host.maxY - 38)
        #expect(frame.size == NSSize(width: 520, height: 460))

        // Compact host window clamps the dialog strictly inside its bounds.
        let compactHost = NSRect(x: 80, y: 80, width: 460, height: 360)
        let clamped = UpdateDialogWindowController.inWindowFrame(
            desiredContentSize: NSSize(width: 520, height: 460),
            minSize: NSSize(width: 440, height: 340),
            maxSize: NSSize(width: 760, height: 760),
            hostFrame: compactHost,
            hostTopInset: 38,
            visibleFrame: display,
            preserveOrigin: false,
            currentFrame: nil
        )
        #expect(clamped.minX >= compactHost.minX)
        #expect(clamped.maxX <= compactHost.maxX)
        #expect(clamped.minY >= compactHost.minY)
        #expect(clamped.maxY <= compactHost.maxY)

        // Preserving origin on host resize pulls the dialog back inside the resized host.
        let resizedHost = NSRect(x: 120, y: 140, width: 620, height: 540)
        let movedBack = UpdateDialogWindowController.inWindowFrame(
            desiredContentSize: NSSize(width: 520, height: 460),
            minSize: NSSize(width: 440, height: 340),
            maxSize: NSSize(width: 760, height: 760),
            hostFrame: resizedHost,
            hostTopInset: 38,
            visibleFrame: display,
            preserveOrigin: true,
            currentFrame: NSRect(x: 500, y: 300, width: 520, height: 460)
        )
        #expect(movedBack.minX >= resizedHost.minX + 16)
        #expect(movedBack.maxX <= resizedHost.maxX - 16)
        #expect(movedBack.minY >= resizedHost.minY + 16)
        #expect(movedBack.maxY <= resizedHost.maxY - 38)

        // Window level stays pinned at >= .floating across all Adeck tabs/windows
        // while Adeck is active, and drops back to host/.normal when inactive so
        // it never floats over other macOS apps.
        #expect(
            UpdateDialogWindowController.pinnedWindowLevel(forHostLevel: .normal, appActive: true)
                == .floating
        )
        #expect(
            UpdateDialogWindowController.pinnedWindowLevel(forHostLevel: .normal, appActive: false)
                == .normal
        )
        #expect(
            UpdateDialogWindowController.pinnedWindowLevel(forHostLevel: .popUpMenu, appActive: true)
                == .popUpMenu
        )
        #expect(
            UpdateDialogWindowController.pinnedWindowLevel(forHostLevel: nil, appActive: true)
                == .floating
        )
        #expect(
            UpdateDialogWindowController.pinnedWindowLevel(forHostLevel: nil, appActive: false)
                == .normal
        )
        #expect(
            UpdateDialogWindowController.collectionBehavior(appActive: true)
                == [.moveToActiveSpace, .fullScreenAuxiliary]
        )
        #expect(
            UpdateDialogWindowController.collectionBehavior(appActive: false)
                == [.fullScreenAuxiliary]
        )
    }

    @MainActor
    @Test func testUpdateDialogKeepsNativeCloseTrafficLightVisibleAndHidesMiniaturizeAndZoom() {
        _ = NSApplication.shared
        let window = EscapeClosableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 220),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        UpdateDialogWindowController.configureDialogTrafficLights(on: window)

        #expect(window.standardWindowButton(.closeButton)?.isHidden == false)
        #expect(window.standardWindowButton(.miniaturizeButton)?.isHidden == true)
        #expect(window.standardWindowButton(.zoomButton)?.isHidden == true)
    }
}
