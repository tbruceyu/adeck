import AdeckCore
import SwiftUI

#if ADECK_CLOUD_PRIVATE
import AdeckCloudCore
import AdeckCloudMacUI

@MainActor
private final class PrivateAdeckCloudExtensionProvider: CloudExtensionProvider {
    var isAvailable: Bool { true }
    var providerDisplayName: String { AdeckCloudConfiguration.providerName }
    var defaultCloudServerURL: String? { AdeckCloudConfiguration.productionServerURL }
    var supportsCloudRemoteAccessLogin: Bool { true }
    var capabilities: CloudCapabilitySummary {
        CloudCapabilitySummary(
            available: true,
            providerName: AdeckCloudConfiguration.providerName,
            supportsE2EESecrets: true,
            supportsBlobSync: false,
            supportsRecycleBin: true,
            supportsConflictResolution: true
        )
    }
}

@MainActor
private final class PrivateAdeckCloudAccountExtensionService: CloudAccountExtensionService {
    var isAvailable: Bool { AdeckCloudMacExtension.isAvailable }
    var defaultCloudServerURL: String? { AdeckCloudMacExtension.defaultServerURL }
    var accountSubtitleKey: String { "account_subtitle" }
    var logoutConfirmMessageKey: String { "account_logout_confirm_message" }

    func isCloudServer(_ server: String) -> Bool {
        AdeckCloudMacExtension.isCloudServer(server)
    }

    private func convert(_ session: AdeckCloudMacAuthenticatedSession) -> MacCloudAuthenticatedSession {
        MacCloudAuthenticatedSession(
            server: session.server,
            token: session.token,
            authSessionID: session.authSessionID,
            userID: session.userID,
            username: session.username,
            email: session.email,
            emailVerified: session.emailVerified,
            requiresEmailBinding: session.requiresEmailBinding
        )
    }

    private func convert(_ context: MacCloudLoginContext) -> AdeckCloudMacLoginCallbacks {
        AdeckCloudMacLoginCallbacks(
            serverURL: context.serverURL,
            deviceName: context.deviceName,
            language: context.language,
            completeSignIn: { [self] session in
                await context.completeSignIn(convert(session))
            }
        )
    }

    private func convert(_ session: MacCloudAccountSessionContext) -> AdeckCloudMacAccountSessionContext {
        AdeckCloudMacAccountSessionContext(
            server: session.server,
            token: session.token,
            authSessionID: session.authSessionID,
            userID: session.userID,
            username: session.username,
            email: session.email,
            emailVerified: session.emailVerified,
            language: session.language
        )
    }

    private func convert(_ callbacks: MacCloudAccountUICallbacks) -> AdeckCloudMacAccountUICallbacks {
        AdeckCloudMacAccountUICallbacks(
            session: convert(callbacks.session),
            onUserUpdated: callbacks.onUserUpdated,
            onUnauthorized: callbacks.onUnauthorized,
            onAttentionChanged: callbacks.onAttentionChanged
        )
    }

    func makeCloudSignInView(context: MacCloudLoginContext) -> AnyView? {
        AdeckCloudMacExtension.makeCloudSignInView(callbacks: convert(context))
    }

    func makeCompactCloudSignInView(
        context: MacCloudLoginContext,
        includeOtherButton: Bool,
        showNotSignedInPrefix: Bool
    ) -> AnyView? {
        AdeckCloudMacExtension.makeCompactCloudSignInView(
            callbacks: convert(context),
            includeOtherButton: includeOtherButton,
            showNotSignedInPrefix: showNotSignedInPrefix
        )
    }

    func makeExperimentalCloudToggleView(
        isEnabled: Binding<Bool>,
        requiresDaemonWarning: Bool,
        language: String
    ) -> AnyView? {
        AdeckCloudMacExtension.makeExperimentalCloudToggleView(
            isEnabled: isEnabled,
            requiresDaemonWarning: requiresDaemonWarning,
            language: language
        )
    }

    func makeAccountConsoleButton(
        forServer server: String,
        compact: Bool,
        language: String
    ) -> AnyView? {
        AdeckCloudMacExtension.makeAccountConsoleButton(
            forServer: server,
            compact: compact,
            language: language
        )
    }

    func makeAccountAttentionBanner(callbacks: MacCloudAccountUICallbacks) -> AnyView? {
        AdeckCloudMacExtension.makeAccountAttentionBanner(callbacks: convert(callbacks))
    }

    func makeAccountSecuritySection(callbacks: MacCloudAccountUICallbacks) -> AnyView? {
        AdeckCloudMacExtension.makeAccountSecuritySection(callbacks: convert(callbacks))
    }

    func makeAccountUsernameEditSheet(callbacks: MacCloudAccountUICallbacks) -> AnyView? {
        AdeckCloudMacExtension.makeAccountUsernameEditSheet(callbacks: convert(callbacks))
    }

    func refreshAccountStatus(
        session: MacCloudAccountSessionContext
    ) async -> MacCloudAccountRefreshResult? {
        guard let result = await AdeckCloudMacExtension.refreshAccountStatus(
            session: convert(session)
        ) else {
            return nil
        }
        return MacCloudAccountRefreshResult(
            email: result.email,
            emailVerified: result.emailVerified,
            needsAttention: result.needsAttention
        )
    }

    @discardableResult
    func handleIncomingAuthCallbackURL(
        _ callbackURL: URL,
        server: String,
        deviceName: String,
        language: String,
        completeSignIn: @escaping (MacCloudAuthenticatedSession) async -> String?
    ) -> Bool {
        AdeckCloudMacExtension.handleIncomingAuthCallbackURL(
            callbackURL,
            server: server,
            deviceName: deviceName,
            language: language,
            completeSignIn: { [self] session in
                await completeSignIn(convert(session))
            }
        )
    }

    func cancelPendingAuth() {
        AdeckCloudMacExtension.cancelPendingAuth()
    }

    func openCloudConsole(forServer server: String) {
        AdeckCloudMacExtension.openCloudConsole(forServer: server)
    }
}
#endif

/// Bootstraps optional Private Cloud extension registration at startup and
/// vends optional Private Cloud SwiftUI sections into the open-source Adeck Hub.
@MainActor
public enum CloudExtensionBootstrap {
    private static var hasBootstrapped = false

    public static func registerIfAvailable() {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        #if ADECK_CLOUD_PRIVATE
        CloudExtensionRegistry.shared.register(PrivateAdeckCloudExtensionProvider())
        CloudAccountExtensionRegistry.shared.register(PrivateAdeckCloudAccountExtensionService())
        #else
        CloudExtensionRegistry.shared.resetToOpenSourceDefault()
        CloudAccountExtensionRegistry.shared.resetToOpenSourceDefault()
        #endif
    }

    public static var isPrivateCloudCompiledIn: Bool {
        #if ADECK_CLOUD_PRIVATE
        return true
        #else
        return false
        #endif
    }

    /// Canonical build edition (`Official` when compiled with `Private/Cloud`,
    /// `Standalone` for pure open-source builds).
    public nonisolated static var buildEdition: AppBuildEdition {
        #if ADECK_CLOUD_PRIVATE
        return .official
        #else
        return .standalone
        #endif
    }

    /// Returns the Private Adeck Cloud Sync v2 & E2EE Secrets Vault control panel
    /// when compiled with `Private/Cloud`, or `nil` in pure open-source builds.
    public static func makePrivateCloudControlPanel(
        daemonBaseURLProvider: @escaping () -> URL?,
        daemonTokenProvider: @escaping () -> String?
    ) -> AnyView? {
        #if ADECK_CLOUD_PRIVATE
        return AnyView(
            AdeckCloudPrivateControlPanel(bridgeProvider: {
                guard let url = daemonBaseURLProvider() else { return nil }
                return AdeckCloudDaemonBridge(baseURL: url, bearerToken: daemonTokenProvider())
            })
        )
        #else
        _ = daemonBaseURLProvider
        _ = daemonTokenProvider
        return nil
        #endif
    }
}
