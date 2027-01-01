import Foundation
import SwiftUI

#if ADECK_CLOUD_PRIVATE
import AdeckCloudCore
import AdeckCloudIOSUI

@MainActor
private final class PrivateAdeckMobileCloudAccountService: MobileCloudAccountService {
    var isAvailable: Bool { AdeckCloudIOSExtension.isAvailable }
    var defaultCloudServerURL: String? { AdeckCloudIOSExtension.defaultServerURL }

    var legalLinks: [MobileCloudLegalLink] {
        AdeckCloudIOSExtension.legalLinks.map {
            MobileCloudLegalLink(
                id: $0.id,
                iconName: $0.iconName,
                title: $0.title,
                url: $0.url
            )
        }
    }

    func isCloudServer(_ server: String) -> Bool {
        AdeckCloudIOSExtension.isCloudServer(server)
    }

    func makeCloudLoginRootView(context: MobileCloudLoginContext) -> AnyView? {
        let callbacks = AdeckCloudIOSLoginCallbacks(
            cloudServer: AdeckCloudIOSExtension.defaultServerURL,
            isAddingAccount: context.isAddingAccount,
            deviceName: context.deviceName,
            hostError: context.hostError,
            versionText: context.versionText,
            clearHostError: context.clearHostError,
            makeLogoView: context.makeLogoView,
            makeNetworkBannerView: context.makeNetworkBannerView,
            makeStandaloneLoginView: context.makeStandaloneLoginView,
            completeSignIn: { session in
                try await context.completeSignIn(
                    MobileCloudAuthenticatedSession(
                        server: session.server,
                        token: session.token,
                        authSessionID: session.authSessionID,
                        userID: session.userID,
                        username: session.username,
                        email: session.email,
                        emailVerified: session.emailVerified,
                        requiresEmailBinding: session.requiresEmailBinding
                    )
                )
            },
            onSignedIn: context.onSignedIn,
            triggerHaptic: Self.mapHaptic(context.triggerHaptic)
        )
        return AdeckCloudIOSExtension.makeLoginRootView(callbacks: callbacks)
    }

    func makeAccountConsoleLinkRow(forServer server: String) -> AnyView? {
        AdeckCloudIOSExtension.makeAccountConsoleLinkRow(forServer: server)
    }

    func makeAccountSecuritySection(callbacks: MobileCloudAccountUICallbacks) -> AnyView? {
        AdeckCloudIOSExtension.makeAccountSecuritySection(
            callbacks: Self.mapAccountCallbacks(callbacks)
        )
    }

    func makeAccountUsernameEditSheet(callbacks: MobileCloudAccountUICallbacks) -> AnyView? {
        AdeckCloudIOSExtension.makeAccountUsernameEditSheet(
            callbacks: Self.mapAccountCallbacks(callbacks)
        )
    }

    func makeSettingsAttentionBanner(callbacks: MobileCloudAccountUICallbacks) -> AnyView? {
        AdeckCloudIOSExtension.makeSettingsAttentionBanner(
            callbacks: Self.mapAccountCallbacks(callbacks)
        )
    }

    func refreshAccountStatus(
        session: MobileCloudAccountSessionContext
    ) async -> MobileCloudAccountRefreshResult? {
        guard let result = await AdeckCloudIOSExtension.refreshAccountStatus(
            session: Self.mapSession(session)
        ) else {
            return nil
        }
        return MobileCloudAccountRefreshResult(
            email: result.email,
            emailVerified: result.emailVerified,
            needsAttention: result.needsAttention
        )
    }

    func deleteAccountWarningMessage(forServer server: String) -> String? {
        AdeckCloudIOSExtension.deleteAccountWarningMessage(forServer: server)
    }

    private static func mapSession(
        _ session: MobileCloudAccountSessionContext
    ) -> AdeckCloudIOSAccountSessionContext {
        AdeckCloudIOSAccountSessionContext(
            accountID: session.accountID,
            server: session.server,
            token: session.token,
            authSessionID: session.authSessionID,
            userID: session.userID,
            username: session.username,
            email: session.email,
            emailVerified: session.emailVerified
        )
    }

    private static func mapAccountCallbacks(
        _ callbacks: MobileCloudAccountUICallbacks
    ) -> AdeckCloudIOSAccountUICallbacks {
        AdeckCloudIOSAccountUICallbacks(
            session: mapSession(callbacks.session),
            onUserUpdated: callbacks.onUserUpdated,
            onUnauthorized: callbacks.onUnauthorized,
            onAttentionChanged: callbacks.onAttentionChanged,
            triggerHaptic: mapHaptic(callbacks.triggerHaptic)
        )
    }

    private static func mapHaptic(
        _ handler: @escaping (MobileCloudHapticKind) -> Void
    ) -> (AdeckCloudIOSHapticKind) -> Void {
        { kind in
            switch kind {
            case .success:
                handler(.success)
            case .error:
                handler(.error)
            }
        }
    }
}
#endif

/// Bootstraps optional Private Cloud account service registration on iOS.
@MainActor
public enum MobileCloudExtensionBootstrap {
    private static var hasBootstrapped = false

    public static func registerIfAvailable() {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        registerDefaultService()
    }

    /// Registers the build's default Cloud service (`Private/Cloud` when
    /// compiled in, or `NoopMobileCloudAccountService` in open-source builds).
    public static func registerDefaultService() {
        #if ADECK_CLOUD_PRIVATE
        MobileCloudAccountRegistry.shared.register(PrivateAdeckMobileCloudAccountService())
        #else
        MobileCloudAccountRegistry.shared.resetToOpenSourceDefault()
        #endif
    }

    public static var isPrivateCloudCompiledIn: Bool {
        #if ADECK_CLOUD_PRIVATE
        return true
        #else
        return false
        #endif
    }

    public static var buildEdition: MobileBuildEdition {
        #if ADECK_CLOUD_PRIVATE
        return .official
        #else
        return .standalone
        #endif
    }
}
