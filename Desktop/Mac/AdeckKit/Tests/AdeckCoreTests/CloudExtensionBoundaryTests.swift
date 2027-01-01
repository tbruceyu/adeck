import SwiftUI
import XCTest
@testable import AdeckCore
@testable import AdeckHUD

@MainActor
private final class MockCloudAccountExtensionService: CloudAccountExtensionService {
    let defaultCloudServerURL: String? = "https://cloud.example.com"
    var isAvailable: Bool { true }
    var accountSubtitleKey: String { "account_subtitle" }
    var logoutConfirmMessageKey: String { "account_logout_confirm_message" }

    func isCloudServer(_ server: String) -> Bool {
        server.trimmingCharacters(in: .whitespacesAndNewlines) == "https://cloud.example.com"
    }

    func makeCloudSignInView(context: MacCloudLoginContext) -> AnyView? {
        _ = context
        return AnyView(EmptyView())
    }

    func makeCompactCloudSignInView(
        context: MacCloudLoginContext,
        includeOtherButton: Bool,
        showNotSignedInPrefix: Bool
    ) -> AnyView? {
        _ = context
        _ = includeOtherButton
        _ = showNotSignedInPrefix
        return AnyView(EmptyView())
    }

    func makeExperimentalCloudToggleView(
        isEnabled: Binding<Bool>,
        requiresDaemonWarning: Bool,
        language: String
    ) -> AnyView? {
        _ = isEnabled
        _ = requiresDaemonWarning
        _ = language
        return AnyView(EmptyView())
    }

    func makeAccountConsoleButton(
        forServer server: String,
        compact: Bool,
        language: String
    ) -> AnyView? {
        _ = compact
        _ = language
        return isCloudServer(server) ? AnyView(EmptyView()) : nil
    }

    func makeAccountAttentionBanner(callbacks: MacCloudAccountUICallbacks) -> AnyView? {
        isCloudServer(callbacks.session.server) ? AnyView(EmptyView()) : nil
    }

    func makeAccountSecuritySection(callbacks: MacCloudAccountUICallbacks) -> AnyView? {
        isCloudServer(callbacks.session.server) ? AnyView(EmptyView()) : nil
    }

    func makeAccountUsernameEditSheet(callbacks: MacCloudAccountUICallbacks) -> AnyView? {
        isCloudServer(callbacks.session.server) ? AnyView(EmptyView()) : nil
    }

    func refreshAccountStatus(
        session: MacCloudAccountSessionContext
    ) async -> MacCloudAccountRefreshResult? {
        guard isCloudServer(session.server) else { return nil }
        return MacCloudAccountRefreshResult(
            email: session.email,
            emailVerified: session.emailVerified,
            needsAttention: !session.emailVerified
        )
    }

    func handleIncomingAuthCallbackURL(
        _ callbackURL: URL,
        server: String,
        deviceName: String,
        language: String,
        completeSignIn: @escaping (MacCloudAuthenticatedSession) async -> String?
    ) -> Bool {
        _ = callbackURL
        _ = server
        _ = deviceName
        _ = language
        _ = completeSignIn
        return false
    }

    func cancelPendingAuth() {}

    func openCloudConsole(forServer server: String) {
        _ = server
    }
}

@MainActor
private final class MockCloudSyncExtensionService: CloudSyncExtensionService {
    var isAvailable: Bool { true }
    var dismissCount = 0

    func makeTitlebarSyncButton(
        bridge: MacCloudSyncStoreBridge,
        isMainWindow: Bool
    ) -> AnyView? {
        _ = bridge
        _ = isMainWindow
        return AnyView(EmptyView())
    }

    func makeProjectWhitelistSection(
        bridge: MacCloudSyncStoreBridge,
        searchQuery: Binding<String>,
        compact: Bool,
        maxListHeight: CGFloat
    ) -> AnyView? {
        _ = bridge
        _ = searchQuery
        _ = compact
        _ = maxListHeight
        return AnyView(EmptyView())
    }

    func dismissTitlebarPanel(for hostWindow: NSWindow) {
        _ = hostWindow
        dismissCount += 1
    }

    func dismissTitlebarPanel(restoreFocus: Bool) {
        _ = restoreFocus
        dismissCount += 1
    }
}

@MainActor
final class CloudExtensionBoundaryTests: XCTestCase {
    override func tearDown() async throws {
        CloudExtensionRegistry.shared.resetToOpenSourceDefault()
        CloudAccountExtensionRegistry.shared.resetToOpenSourceDefault()
        CloudSyncExtensionRegistry.shared.resetToOpenSourceDefault()
        try await super.tearDown()
    }

    private func sampleLoginContext(server: String) -> MacCloudLoginContext {
        MacCloudLoginContext(
            serverURL: server,
            deviceName: "Test Mac",
            language: "en",
            completeSignIn: { _ in nil }
        )
    }

    private func sampleAccountCallbacks(server: String) -> MacCloudAccountUICallbacks {
        MacCloudAccountUICallbacks(
            session: MacCloudAccountSessionContext(
                server: server,
                token: "tok-test",
                authSessionID: "sess-1",
                userID: "user-1",
                username: "tester",
                email: nil,
                emailVerified: false,
                language: "en"
            ),
            onUserUpdated: { _, _, _ in },
            onUnauthorized: { _ in },
            onAttentionChanged: { _ in }
        )
    }

    func testExtensionBootstrapMatchesCompileMode() {
        CloudExtensionBootstrap.registerIfAvailable()
        var toggleState = false
        let toggleBinding = Binding(get: { toggleState }, set: { toggleState = $0 })
        #if ADECK_CLOUD_PRIVATE
        XCTAssertTrue(CloudExtensionBootstrap.isPrivateCloudCompiledIn)
        XCTAssertEqual(CloudExtensionBootstrap.buildEdition, .official)
        XCTAssertTrue(CloudExtensionRegistry.shared.isCloudAvailable)
        XCTAssertTrue(CloudExtensionRegistry.shared.supportsCloudRemoteAccessLogin)
        XCTAssertNotNil(CloudExtensionRegistry.shared.provider.defaultCloudServerURL)
        XCTAssertTrue(CloudAccountExtensionRegistry.shared.isCloudAccountAvailable)

        let cloudServer = CloudAccountExtensionRegistry.shared.service.defaultCloudServerURL ?? ""
        XCTAssertFalse(cloudServer.isEmpty)
        XCTAssertTrue(CloudAccountExtensionRegistry.shared.service.isCloudServer(cloudServer))
        XCTAssertFalse(CloudAccountExtensionRegistry.shared.service.isCloudServer("https://relay.example.com"))
        XCTAssertEqual(CloudAccountExtensionRegistry.shared.service.accountSubtitleKey, "account_subtitle")

        let loginCtx = sampleLoginContext(server: cloudServer)
        let accountCallbacks = sampleAccountCallbacks(server: cloudServer)
        let standaloneCallbacks = sampleAccountCallbacks(server: "https://relay.example.com")

        XCTAssertNotNil(CloudAccountExtensionRegistry.shared.service.makeCloudSignInView(context: loginCtx))
        XCTAssertNotNil(
            CloudAccountExtensionRegistry.shared.service.makeCompactCloudSignInView(
                context: loginCtx,
                includeOtherButton: true,
                showNotSignedInPrefix: false
            )
        )
        XCTAssertNotNil(
            CloudAccountExtensionRegistry.shared.service.makeExperimentalCloudToggleView(
                isEnabled: toggleBinding,
                requiresDaemonWarning: false,
                language: "en"
            )
        )
        XCTAssertNotNil(
            CloudAccountExtensionRegistry.shared.service.makeAccountConsoleButton(
                forServer: cloudServer,
                compact: false,
                language: "en"
            )
        )
        XCTAssertNil(
            CloudAccountExtensionRegistry.shared.service.makeAccountConsoleButton(
                forServer: "https://relay.example.com",
                compact: false,
                language: "en"
            )
        )
        XCTAssertNotNil(
            CloudAccountExtensionRegistry.shared.service.makeAccountAttentionBanner(
                callbacks: accountCallbacks
            )
        )
        XCTAssertNil(
            CloudAccountExtensionRegistry.shared.service.makeAccountAttentionBanner(
                callbacks: standaloneCallbacks
            )
        )
        XCTAssertNotNil(
            CloudAccountExtensionRegistry.shared.service.makeAccountSecuritySection(
                callbacks: accountCallbacks
            )
        )
        XCTAssertNotNil(
            CloudAccountExtensionRegistry.shared.service.makeAccountUsernameEditSheet(
                callbacks: accountCallbacks
            )
        )
        XCTAssertNotNil(
            CloudExtensionBootstrap.makePrivateCloudControlPanel(
                daemonBaseURLProvider: { URL(string: "http://127.0.0.1:18443") },
                daemonTokenProvider: { nil }
            )
        )
        XCTAssertTrue(CloudSyncExtensionRegistry.shared.isCloudSyncAvailable)
        let syncBridge = MacCloudSyncStoreBridge()
        var whitelistQuery = ""
        let whitelistBinding = Binding(get: { whitelistQuery }, set: { whitelistQuery = $0 })
        XCTAssertNotNil(
            CloudSyncExtensionRegistry.shared.service.makeTitlebarSyncButton(
                bridge: syncBridge,
                isMainWindow: true
            )
        )
        XCTAssertNotNil(
            CloudSyncExtensionRegistry.shared.service.makeProjectWhitelistSection(
                bridge: syncBridge,
                searchQuery: whitelistBinding,
                compact: true,
                maxListHeight: 264
            )
        )
        #else
        let loginCtx = sampleLoginContext(server: "https://relay.example.com")
        let callbacks = sampleAccountCallbacks(server: "https://relay.example.com")
        XCTAssertFalse(CloudExtensionBootstrap.isPrivateCloudCompiledIn)
        XCTAssertEqual(CloudExtensionBootstrap.buildEdition, .standalone)
        XCTAssertFalse(CloudExtensionRegistry.shared.isCloudAvailable)
        XCTAssertFalse(CloudExtensionRegistry.shared.supportsCloudRemoteAccessLogin)
        XCTAssertNil(CloudExtensionRegistry.shared.provider.defaultCloudServerURL)
        XCTAssertFalse(CloudAccountExtensionRegistry.shared.isCloudAccountAvailable)
        XCTAssertNil(CloudAccountExtensionRegistry.shared.service.defaultCloudServerURL)
        XCTAssertFalse(CloudAccountExtensionRegistry.shared.service.isCloudServer("https://relay.example.com"))
        XCTAssertEqual(
            CloudAccountExtensionRegistry.shared.service.accountSubtitleKey,
            "account_subtitle_standalone"
        )
        XCTAssertEqual(
            CloudAccountExtensionRegistry.shared.service.logoutConfirmMessageKey,
            "account_logout_confirm_message_standalone"
        )
        XCTAssertNil(CloudAccountExtensionRegistry.shared.service.makeCloudSignInView(context: loginCtx))
        XCTAssertNil(
            CloudAccountExtensionRegistry.shared.service.makeCompactCloudSignInView(
                context: loginCtx,
                includeOtherButton: true,
                showNotSignedInPrefix: false
            )
        )
        XCTAssertNil(
            CloudAccountExtensionRegistry.shared.service.makeExperimentalCloudToggleView(
                isEnabled: toggleBinding,
                requiresDaemonWarning: false,
                language: "en"
            )
        )
        XCTAssertNil(
            CloudAccountExtensionRegistry.shared.service.makeAccountConsoleButton(
                forServer: "https://relay.example.com",
                compact: false,
                language: "en"
            )
        )
        XCTAssertNil(
            CloudAccountExtensionRegistry.shared.service.makeAccountAttentionBanner(callbacks: callbacks)
        )
        XCTAssertNil(
            CloudAccountExtensionRegistry.shared.service.makeAccountSecuritySection(callbacks: callbacks)
        )
        XCTAssertNil(
            CloudAccountExtensionRegistry.shared.service.makeAccountUsernameEditSheet(callbacks: callbacks)
        )
        XCTAssertNil(
            CloudExtensionBootstrap.makePrivateCloudControlPanel(
                daemonBaseURLProvider: { URL(string: "http://127.0.0.1:18443") },
                daemonTokenProvider: { nil }
            )
        )
        XCTAssertFalse(CloudSyncExtensionRegistry.shared.isCloudSyncAvailable)
        let syncBridge = MacCloudSyncStoreBridge()
        var whitelistQuery = ""
        let whitelistBinding = Binding(get: { whitelistQuery }, set: { whitelistQuery = $0 })
        XCTAssertNil(
            CloudSyncExtensionRegistry.shared.service.makeTitlebarSyncButton(
                bridge: syncBridge,
                isMainWindow: true
            )
        )
        XCTAssertNil(
            CloudSyncExtensionRegistry.shared.service.makeProjectWhitelistSection(
                bridge: syncBridge,
                searchQuery: whitelistBinding,
                compact: true,
                maxListHeight: 264
            )
        )
        #endif
    }

    func testCloudAccountExtensionSPISwitchesBetweenNoopAndRegisteredService() {
        var toggleState = false
        let toggleBinding = Binding(get: { toggleState }, set: { toggleState = $0 })
        let loginCtx = sampleLoginContext(server: "https://cloud.example.com")

        // Default standalone SPI returns empty service and hides Cloud search entries.
        CloudAccountExtensionRegistry.shared.resetToOpenSourceDefault()
        XCTAssertFalse(CloudAccountExtensionRegistry.shared.isCloudAccountAvailable)
        XCTAssertNil(CloudAccountExtensionRegistry.shared.service.makeCloudSignInView(context: loginCtx))
        XCTAssertNil(
            CloudAccountExtensionRegistry.shared.service.makeExperimentalCloudToggleView(
                isEnabled: toggleBinding,
                requiresDaemonWarning: false,
                language: "en"
            )
        )
        XCTAssertFalse(
            SettingsSearchCatalog.search("Adeck Cloud", l10n: L10n.shared)
                .contains(where: { $0.id == "experimental.aiVault" })
        )

        // Registering a Cloud SPI enables Cloud sign-in UI, toggle, and search entry.
        CloudAccountExtensionRegistry.shared.register(MockCloudAccountExtensionService())
        XCTAssertTrue(CloudAccountExtensionRegistry.shared.isCloudAccountAvailable)
        XCTAssertEqual(CloudAccountExtensionRegistry.shared.service.defaultCloudServerURL, "https://cloud.example.com")
        XCTAssertTrue(CloudAccountExtensionRegistry.shared.service.isCloudServer("https://cloud.example.com"))
        XCTAssertEqual(CloudAccountExtensionRegistry.shared.service.accountSubtitleKey, "account_subtitle")
        XCTAssertNotNil(CloudAccountExtensionRegistry.shared.service.makeCloudSignInView(context: loginCtx))
        XCTAssertNotNil(
            CloudAccountExtensionRegistry.shared.service.makeExperimentalCloudToggleView(
                isEnabled: toggleBinding,
                requiresDaemonWarning: false,
                language: "en"
            )
        )
        XCTAssertTrue(
            SettingsSearchCatalog.search("Adeck Cloud", l10n: L10n.shared)
                .contains(where: { $0.id == "experimental.aiVault" })
        )
    }

    func testCloudSyncExtensionSPISwitchesBetweenNoopAndRegisteredService() {
        let syncBridge = MacCloudSyncStoreBridge()
        var query = ""
        let binding = Binding(get: { query }, set: { query = $0 })

        CloudSyncExtensionRegistry.shared.resetToOpenSourceDefault()
        XCTAssertFalse(CloudSyncExtensionRegistry.shared.isCloudSyncAvailable)
        XCTAssertNil(
            CloudSyncExtensionRegistry.shared.service.makeTitlebarSyncButton(
                bridge: syncBridge,
                isMainWindow: true
            )
        )
        XCTAssertNil(
            CloudSyncExtensionRegistry.shared.service.makeProjectWhitelistSection(
                bridge: syncBridge,
                searchQuery: binding,
                compact: false,
                maxListHeight: 240
            )
        )

        let mock = MockCloudSyncExtensionService()
        CloudSyncExtensionRegistry.shared.register(mock)
        XCTAssertTrue(CloudSyncExtensionRegistry.shared.isCloudSyncAvailable)
        XCTAssertNotNil(
            CloudSyncExtensionRegistry.shared.service.makeTitlebarSyncButton(
                bridge: syncBridge,
                isMainWindow: true
            )
        )
        XCTAssertNotNil(
            CloudSyncExtensionRegistry.shared.service.makeProjectWhitelistSection(
                bridge: syncBridge,
                searchQuery: binding,
                compact: false,
                maxListHeight: 240
            )
        )
        CloudSyncExtensionRegistry.shared.service.dismissTitlebarPanel(restoreFocus: false)
        XCTAssertEqual(mock.dismissCount, 1)
    }
}
