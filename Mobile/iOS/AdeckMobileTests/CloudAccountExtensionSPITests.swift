import AdeckMobileCloudBridge
import Foundation
import SwiftUI
import Testing
@testable import Adeck

@MainActor
private final class MockMobileCloudAccountService: MobileCloudAccountService {
    let defaultCloudServerURL: String?

    init(defaultCloudServerURL: String? = "https://cloud.example.test") {
        self.defaultCloudServerURL = defaultCloudServerURL
    }

    var isAvailable: Bool { true }

    var legalLinks: [MobileCloudLegalLink] {
        [
            MobileCloudLegalLink(
                id: "privacy",
                iconName: "hand.raised.fill",
                title: "Privacy Policy",
                url: URL(string: "https://cloud.example.test/privacy")!
            ),
        ]
    }

    func isCloudServer(_ server: String) -> Bool {
        guard let defaultCloudServerURL else { return false }
        return RemoteServerDefaults.normalized(server) == RemoteServerDefaults.normalized(defaultCloudServerURL)
    }

    func makeCloudLoginRootView(context: MobileCloudLoginContext) -> AnyView? {
        _ = context
        return AnyView(EmptyView())
    }

    func makeAccountConsoleLinkRow(forServer server: String) -> AnyView? {
        isCloudServer(server) ? AnyView(EmptyView()) : nil
    }

    func makeAccountSecuritySection(callbacks: MobileCloudAccountUICallbacks) -> AnyView? {
        isCloudServer(callbacks.session.server) ? AnyView(EmptyView()) : nil
    }

    func makeAccountUsernameEditSheet(callbacks: MobileCloudAccountUICallbacks) -> AnyView? {
        isCloudServer(callbacks.session.server) ? AnyView(EmptyView()) : nil
    }

    func makeSettingsAttentionBanner(callbacks: MobileCloudAccountUICallbacks) -> AnyView? {
        isCloudServer(callbacks.session.server) ? AnyView(EmptyView()) : nil
    }

    func refreshAccountStatus(
        session: MobileCloudAccountSessionContext
    ) async -> MobileCloudAccountRefreshResult? {
        guard isCloudServer(session.server) else { return nil }
        return MobileCloudAccountRefreshResult(
            email: "dev@example.test",
            emailVerified: true,
            needsAttention: false
        )
    }

    func deleteAccountWarningMessage(forServer server: String) -> String? {
        isCloudServer(server) ? "Cloud delete warning" : nil
    }
}

@Suite
struct CloudAccountExtensionSPITests {
    @MainActor
    private func makeTestLoginContext() -> MobileCloudLoginContext {
        MobileCloudLoginContext(
            isAddingAccount: false,
            deviceName: "iPhone 17 Pro",
            hostError: nil,
            versionText: "Adeck Mobile · Test",
            clearHostError: {},
            makeLogoView: { AnyView(EmptyView()) },
            makeNetworkBannerView: { _ in nil },
            makeStandaloneLoginView: { AnyView(EmptyView()) },
            completeSignIn: { _ in },
            onSignedIn: nil,
            triggerHaptic: { _ in }
        )
    }

    @MainActor
    private func makeTestAccountCallbacks(server: String) -> MobileCloudAccountUICallbacks {
        MobileCloudAccountUICallbacks(
            session: MobileCloudAccountSessionContext(
                accountID: "acct-1",
                server: server,
                token: "tok-1",
                authSessionID: "sess-1",
                userID: "user-1",
                username: "dev.user",
                email: nil,
                emailVerified: false
            ),
            onUserUpdated: { _, _, _ in },
            onUnauthorized: { _ in },
            onAttentionChanged: { _ in },
            triggerHaptic: { _ in }
        )
    }

    @MainActor
    @Test
    func openSourceDefaultUsesNoopCloudService() async {
        MobileCloudAccountRegistry.shared.resetToOpenSourceDefault()
        defer { MobileCloudExtensionBootstrap.registerDefaultService() }

        let service = MobileCloudAccountRegistry.shared.service
        let callbacks = makeTestAccountCallbacks(server: "https://relay.example.com")

        #expect(!MobileCloudAccountRegistry.shared.isCloudAccountAvailable)
        #expect(service.defaultCloudServerURL == nil)
        #expect(!service.isCloudServer("https://relay.example.com"))
        #expect(service.makeCloudLoginRootView(context: makeTestLoginContext()) == nil)
        #expect(service.makeAccountConsoleLinkRow(forServer: "https://relay.example.com") == nil)
        #expect(service.makeAccountSecuritySection(callbacks: callbacks) == nil)
        #expect(service.makeAccountUsernameEditSheet(callbacks: callbacks) == nil)
        #expect(service.makeSettingsAttentionBanner(callbacks: callbacks) == nil)
        #expect(await service.refreshAccountStatus(session: callbacks.session) == nil)
        #expect(service.legalLinks.isEmpty)
        #expect(service.deleteAccountWarningMessage(forServer: "https://relay.example.com") == nil)

        let store = MobileStore()
        #expect(store.isActiveAccountStandalone)
        #expect(!store.accountNeedsAttention)
    }

    @MainActor
    @Test
    func customSPIServiceOverridesNoopAndBridgesCapabilities() async {
        defer { MobileCloudExtensionBootstrap.registerDefaultService() }

        let service = MockMobileCloudAccountService()
        MobileCloudAccountRegistry.shared.register(service)

        let cloudCallbacks = makeTestAccountCallbacks(server: "https://cloud.example.test")
        let standaloneCallbacks = makeTestAccountCallbacks(server: "https://relay.example.com")

        #expect(MobileCloudAccountRegistry.shared.isCloudAccountAvailable)
        #expect(service.defaultCloudServerURL == "https://cloud.example.test")
        #expect(service.isCloudServer("https://cloud.example.test"))
        #expect(!service.isCloudServer("https://relay.example.com"))
        #expect(service.makeCloudLoginRootView(context: makeTestLoginContext()) != nil)
        #expect(service.makeAccountConsoleLinkRow(forServer: "https://cloud.example.test") != nil)
        #expect(service.makeAccountConsoleLinkRow(forServer: "https://relay.example.com") == nil)
        #expect(service.makeAccountSecuritySection(callbacks: cloudCallbacks) != nil)
        #expect(service.makeAccountSecuritySection(callbacks: standaloneCallbacks) == nil)
        #expect(service.makeAccountUsernameEditSheet(callbacks: cloudCallbacks) != nil)
        #expect(service.makeAccountUsernameEditSheet(callbacks: standaloneCallbacks) == nil)
        #expect(service.makeSettingsAttentionBanner(callbacks: cloudCallbacks) != nil)
        #expect(service.makeSettingsAttentionBanner(callbacks: standaloneCallbacks) == nil)
        #expect(await service.refreshAccountStatus(session: cloudCallbacks.session)?.emailVerified == true)
        #expect(await service.refreshAccountStatus(session: standaloneCallbacks.session) == nil)
        #expect(!service.legalLinks.isEmpty)
        #expect(service.deleteAccountWarningMessage(forServer: "https://cloud.example.test") != nil)
        #expect(service.deleteAccountWarningMessage(forServer: "https://relay.example.com") == nil)
    }

    @MainActor
    @Test
    func bootstrapMatchesCompiledEdition() {
        MobileCloudExtensionBootstrap.registerDefaultService()
        defer { MobileCloudExtensionBootstrap.registerDefaultService() }

        let service = MobileCloudAccountRegistry.shared.service
        if MobileCloudExtensionBootstrap.isPrivateCloudCompiledIn {
            #expect(MobileCloudExtensionBootstrap.buildEdition == .official)
            #expect(MobileCloudAccountRegistry.shared.isCloudAccountAvailable)
            let cloudServer = service.defaultCloudServerURL
            #expect(cloudServer != nil)
            #expect(service.makeCloudLoginRootView(context: makeTestLoginContext()) != nil)
            if let cloudServer {
                let cloudCallbacks = makeTestAccountCallbacks(server: cloudServer)
                #expect(service.isCloudServer(cloudServer))
                #expect(service.makeAccountConsoleLinkRow(forServer: cloudServer) != nil)
                #expect(service.makeAccountSecuritySection(callbacks: cloudCallbacks) != nil)
                #expect(service.makeAccountUsernameEditSheet(callbacks: cloudCallbacks) != nil)
                #expect(service.makeSettingsAttentionBanner(callbacks: cloudCallbacks) != nil)
                #expect(service.deleteAccountWarningMessage(forServer: cloudServer) != nil)
            }
            let standaloneCallbacks = makeTestAccountCallbacks(server: "https://relay.example.com")
            #expect(!service.isCloudServer("https://relay.example.com"))
            #expect(service.makeAccountConsoleLinkRow(forServer: "https://relay.example.com") == nil)
            #expect(service.makeAccountSecuritySection(callbacks: standaloneCallbacks) == nil)
            #expect(!service.legalLinks.isEmpty)
        } else {
            #expect(MobileCloudExtensionBootstrap.buildEdition == .standalone)
            #expect(!MobileCloudAccountRegistry.shared.isCloudAccountAvailable)
            #expect(service.defaultCloudServerURL == nil)
            #expect(service.legalLinks.isEmpty)
        }
    }
}
