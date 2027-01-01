import Testing
import Foundation
import Sparkle
@testable import Adeck

struct UpdateStateTests {
    // MARK: - Equatable Tests

    @Test func testIdleEquality() {
        let state1: UpdateState = .idle
        let state2: UpdateState = .idle
        #expect(state1 == state2)
    }

    @Test func testLocalFeedOverrideAcceptsOnlyLoopbackURLs() {
        #expect(
            AdeckUpdateFeed.localOverrideFeedURL(
                environment: ["ADECK_UPDATE_FEED_URL": "http://127.0.0.1:8787/appcast.xml"]
            ) == "http://127.0.0.1:8787/appcast.xml"
        )
        #expect(
            AdeckUpdateFeed.localOverrideFeedURL(
                environment: ["ADECK_UPDATE_FEED_URL": "http://localhost:9000/appcast.xml"]
            ) == "http://localhost:9000/appcast.xml"
        )
        // Non-loopback, credentialed, or non-HTTP URLs must be rejected.
        #expect(
            AdeckUpdateFeed.localOverrideFeedURL(
                environment: ["ADECK_UPDATE_FEED_URL": "https://evil.example.com/appcast.xml"]
            ) == nil
        )
        #expect(
            AdeckUpdateFeed.localOverrideFeedURL(
                environment: ["ADECK_UPDATE_FEED_URL": "http://user:pass@127.0.0.1:8787/appcast.xml"]
            ) == nil
        )
        #expect(
            AdeckUpdateFeed.localOverrideFeedURL(
                environment: ["ADECK_UPDATE_FEED_URL": "file:///tmp/appcast.xml"]
            ) == nil
        )
        #expect(AdeckUpdateFeed.localOverrideFeedURL(environment: [:]) == nil)
    }

    @Test func testLocalFeedRequestValidatesLoopbackTTLAndTargetBundle() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = AdeckUpdateFeed.localFeedRequestURL(baseDirectoryURL: dir)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let now = Date()

        // Valid loopback request matching bundle path.
        let valid = LocalSparkleFeedRequest(
            version: LocalSparkleFeedRequest.currentVersion,
            feedURL: "http://127.0.0.1:43210/appcast.xml",
            requestedAt: now,
            targetBundlePath: "/Applications/Adeck.app",
            autoConfirm: true
        )
        try encoder.encode(valid).write(to: fileURL)

        let loaded = AdeckUpdateFeed.localFeedRequest(
            baseDirectoryURL: dir,
            bundlePath: "/Applications/Adeck.app",
            now: now.addingTimeInterval(10)
        )
        #expect(loaded?.feedURL == "http://127.0.0.1:43210/appcast.xml")
        #expect(loaded?.autoConfirm == true)
        #expect(
            AdeckUpdateFeed.shouldAutoConfirmLocalOverride(
                environment: [:],
                baseDirectoryURL: dir,
                bundlePath: "/Applications/Adeck.app",
                now: now.addingTimeInterval(10)
            ) == true
        )

        // Mismatched bundle path must not consume the request.
        #expect(
            AdeckUpdateFeed.localFeedRequest(
                baseDirectoryURL: dir,
                bundlePath: "/tmp/Other.app",
                now: now.addingTimeInterval(10)
            ) == nil
        )

        // Expired request must be rejected and removed.
        #expect(
            AdeckUpdateFeed.localFeedRequest(
                baseDirectoryURL: dir,
                bundlePath: "/Applications/Adeck.app",
                now: now.addingTimeInterval(LocalSparkleFeedRequest.maxAge + 5)
            ) == nil
        )
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // Non-loopback host in request file must be rejected and removed.
        let evil = LocalSparkleFeedRequest(
            version: LocalSparkleFeedRequest.currentVersion,
            feedURL: "https://evil.example.com/appcast.xml",
            requestedAt: now,
            targetBundlePath: "/Applications/Adeck.app",
            autoConfirm: true
        )
        try encoder.encode(evil).write(to: fileURL)
        #expect(
            AdeckUpdateFeed.localFeedRequest(
                baseDirectoryURL: dir,
                bundlePath: "/Applications/Adeck.app",
                now: now
            ) == nil
        )
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func testCheckingEquality() {
        let state1: UpdateState = .checking(.init(cancel: {}))
        let state2: UpdateState = .checking(.init(cancel: {}))
        #expect(state1 == state2)
    }

    @Test func testNotFoundEquality() {
        let state1: UpdateState = .notFound(.init(acknowledgement: {}))
        let state2: UpdateState = .notFound(.init(acknowledgement: {}))
        #expect(state1 == state2)
    }

    @Test func testInstallingEquality() {
        let state1: UpdateState = .installing(.init(retryTerminatingApplication: {}))
        let state2: UpdateState = .installing(.init(retryTerminatingApplication: {}))
        #expect(state1 == state2)
    }

    @Test func testPermissionRequestEquality() {
        let request1 = SPUUpdatePermissionRequest(systemProfile: [])
        let request2 = SPUUpdatePermissionRequest(systemProfile: [])
        let state1: UpdateState = .permissionRequest(.init(request: request1, reply: { _ in }))
        let state2: UpdateState = .permissionRequest(.init(request: request2, reply: { _ in }))
        #expect(state1 == state2)
    }

    @Test func testDownloadingEqualityWithSameProgress() {
        let state1: UpdateState = .downloading(.init(cancel: {}, expectedLength: 1000, progress: 500))
        let state2: UpdateState = .downloading(.init(cancel: {}, expectedLength: 1000, progress: 500))
        #expect(state1 == state2)
    }

    @Test func testDownloadingInequalityWithDifferentProgress() {
        let state1: UpdateState = .downloading(.init(cancel: {}, expectedLength: 1000, progress: 500))
        let state2: UpdateState = .downloading(.init(cancel: {}, expectedLength: 1000, progress: 600))
        #expect(state1 != state2)
    }

    @Test func testDownloadingInequalityWithDifferentExpectedLength() {
        let state1: UpdateState = .downloading(.init(cancel: {}, expectedLength: 1000, progress: 500))
        let state2: UpdateState = .downloading(.init(cancel: {}, expectedLength: 2000, progress: 500))
        #expect(state1 != state2)
    }

    @Test func testDownloadingEqualityWithNilExpectedLength() {
        let state1: UpdateState = .downloading(.init(cancel: {}, expectedLength: nil, progress: 500))
        let state2: UpdateState = .downloading(.init(cancel: {}, expectedLength: nil, progress: 500))
        #expect(state1 == state2)
    }

    @Test func testExtractingEqualityWithSameProgress() {
        let state1: UpdateState = .extracting(.init(progress: 0.5))
        let state2: UpdateState = .extracting(.init(progress: 0.5))
        #expect(state1 == state2)
    }

    @Test func testExtractingInequalityWithDifferentProgress() {
        let state1: UpdateState = .extracting(.init(progress: 0.5))
        let state2: UpdateState = .extracting(.init(progress: 0.6))
        #expect(state1 != state2)
    }

    @Test func testErrorEqualityWithSameDescription() {
        let error1 = NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Error message"])
        let error2 = NSError(domain: "Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "Error message"])
        let state1: UpdateState = .error(.init(error: error1, retry: {}, dismiss: {}))
        let state2: UpdateState = .error(.init(error: error2, retry: {}, dismiss: {}))
        #expect(state1 == state2)
    }

    @Test func testErrorInequalityWithDifferentDescription() {
        let error1 = NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Error 1"])
        let error2 = NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Error 2"])
        let state1: UpdateState = .error(.init(error: error1, retry: {}, dismiss: {}))
        let state2: UpdateState = .error(.init(error: error2, retry: {}, dismiss: {}))
        #expect(state1 != state2)
    }

    @Test func testDifferentStatesAreNotEqual() {
        let state1: UpdateState = .idle
        let state2: UpdateState = .checking(.init(cancel: {}))
        #expect(state1 != state2)
    }

    // MARK: - isHidden Tests

    @Test(
        arguments: [
            (UpdateState.idle, true),
            (.installing(.init(appcastItem: .empty(), retryTerminatingApplication: {})), true),
            (.checking(.init(cancel: {})), false),
            (.installing(.init(retryTerminatingApplication: {})), false)
        ]
    )
    func testIsHidden(_ state: UpdateState, expected: Bool) {
        #expect(state.isHidden == expected)
    }

    // MARK: - shouldTerminateWithoutWarning Tests

    @Test(
        arguments: [
            (UpdateState.idle, false),
            (.installing(.init(appcastItem: .empty(), retryTerminatingApplication: {})), false),
            (.installing(.init(retryTerminatingApplication: {})), true)
        ]
    )
    func testShouldTerminateWithoutWarning(_ state: UpdateState, expected: Bool) {
        #expect(state.shouldTerminateWithoutWarning == expected)
    }

    // MARK: - Dismiss vs Skip & Release Notes Tests

    private final class ChoiceBox: @unchecked Sendable {
        var value: SPUUserUpdateChoice?
    }

    @Test func testDismissBannerRepliesDismissAndResetsToIdle() {
        let received = ChoiceBox()
        var state: UpdateState = .updateAvailable(.init(
            appcastItem: .empty(),
            reply: { choice in received.value = choice }
        ))

        state.dismissBanner()

        #expect(received.value == .dismiss)
        #expect(state == .idle)
    }

    @Test func testSkipRepliesSkipAndResetsToIdle() {
        let received = ChoiceBox()
        var state: UpdateState = .updateAvailable(.init(
            appcastItem: .empty(),
            reply: { choice in received.value = choice }
        ))

        state.skip()

        #expect(received.value == .skip)
        #expect(state == .idle)
    }

    @Test func testReadyToInstallConfirmAndDismiss() {
        let confirmed = ChoiceBox()
        var readyForConfirm: UpdateState = .readyToInstall(.init(
            appcastItem: .empty(),
            reply: { choice in confirmed.value = choice }
        ))
        readyForConfirm.confirm()
        #expect(confirmed.value == .install)

        let dismissed = ChoiceBox()
        var readyForDismiss: UpdateState = .readyToInstall(.init(
            appcastItem: .empty(),
            reply: { choice in dismissed.value = choice }
        ))
        readyForDismiss.dismissBanner()
        #expect(dismissed.value == .dismiss)
        #expect(readyForDismiss == .idle)
    }

    @Test func testDownloadedReleaseNotesUpdatesEqualityAndContent() {
        let base = UpdateState.updateAvailable(.init(
            appcastItem: .empty(),
            reply: { _ in }
        ))
        let withNotes = UpdateState.updateAvailable(.init(
            appcastItem: .empty(),
            reply: { _ in },
            downloadedReleaseNotes: .init(text: "<p>Release notes</p>", mimeType: "text/html")
        ))
        #expect(base != withNotes)

        if case .updateAvailable(let available) = withNotes {
            #expect(available.releaseNotesContent == .html("<p>Release notes</p>"))
        } else {
            Issue.record("Expected updateAvailable state")
        }
    }
}
