import Foundation
import SwiftUI

/// Build edition reflecting whether optional Private Cloud extensions
/// are compiled into this iOS binary (`official`) or omitted (`standalone`).
public enum MobileBuildEdition: String, Sendable, Equatable {
    case standalone = "Standalone"
    case official = "Official"
}

/// Haptic feedback kind dispatched back to the host iOS app.
public enum MobileCloudHapticKind: Sendable {
    case success
    case error
}

/// Authenticated session handed back to the host iOS app after an external
/// Cloud extension completes sign-in.
public struct MobileCloudAuthenticatedSession: Equatable, Sendable {
    public let server: String
    public let token: String
    public let authSessionID: String
    public let userID: String
    public let username: String
    public let email: String?
    public let emailVerified: Bool?
    public let requiresEmailBinding: Bool?

    public init(
        server: String,
        token: String,
        authSessionID: String,
        userID: String,
        username: String,
        email: String? = nil,
        emailVerified: Bool? = nil,
        requiresEmailBinding: Bool? = nil
    ) {
        self.server = server
        self.token = token
        self.authSessionID = authSessionID
        self.userID = userID
        self.username = username
        self.email = email
        self.emailVerified = emailVerified
        self.requiresEmailBinding = requiresEmailBinding
    }
}

/// Host callbacks and state passed into an optional Private Cloud login root view.
/// Open-source `Mobile/iOS` contains zero Cloud auth networking; the extension
/// performs sign-in itself and returns the authenticated session via `completeSignIn`.
@MainActor
public struct MobileCloudLoginContext {
    public let isAddingAccount: Bool
    public let deviceName: String
    public let hostError: String?
    public let versionText: String
    public let clearHostError: () -> Void
    public let makeLogoView: () -> AnyView
    public let makeNetworkBannerView: (_ server: String) -> AnyView?
    public let makeStandaloneLoginView: () -> AnyView
    public let completeSignIn: (_ session: MobileCloudAuthenticatedSession) async throws -> Void
    public let onSignedIn: (() -> Void)?
    public let triggerHaptic: (MobileCloudHapticKind) -> Void

    public init(
        isAddingAccount: Bool,
        deviceName: String,
        hostError: String?,
        versionText: String,
        clearHostError: @escaping () -> Void,
        makeLogoView: @escaping () -> AnyView,
        makeNetworkBannerView: @escaping (_ server: String) -> AnyView?,
        makeStandaloneLoginView: @escaping () -> AnyView,
        completeSignIn: @escaping (_ session: MobileCloudAuthenticatedSession) async throws -> Void,
        onSignedIn: (() -> Void)?,
        triggerHaptic: @escaping (MobileCloudHapticKind) -> Void
    ) {
        self.isAddingAccount = isAddingAccount
        self.deviceName = deviceName
        self.hostError = hostError
        self.versionText = versionText
        self.clearHostError = clearHostError
        self.makeLogoView = makeLogoView
        self.makeNetworkBannerView = makeNetworkBannerView
        self.makeStandaloneLoginView = makeStandaloneLoginView
        self.completeSignIn = completeSignIn
        self.onSignedIn = onSignedIn
        self.triggerHaptic = triggerHaptic
    }
}

/// Snapshot of the active signed-in session passed across SPI into optional
/// Private Cloud account management UI.
public struct MobileCloudAccountSessionContext: Equatable, Sendable {
    public let accountID: String
    public let server: String
    public let token: String
    public let authSessionID: String
    public let userID: String
    public let username: String
    public let email: String?
    public let emailVerified: Bool

    public init(
        accountID: String,
        server: String,
        token: String,
        authSessionID: String,
        userID: String,
        username: String,
        email: String?,
        emailVerified: Bool
    ) {
        self.accountID = accountID
        self.server = server
        self.token = token
        self.authSessionID = authSessionID
        self.userID = userID
        self.username = username
        self.email = email
        self.emailVerified = emailVerified
    }
}

/// Result returned when the Private Cloud extension refreshes account status.
public struct MobileCloudAccountRefreshResult: Equatable, Sendable {
    public let email: String?
    public let emailVerified: Bool
    public let needsAttention: Bool

    public init(email: String?, emailVerified: Bool, needsAttention: Bool) {
        self.email = email
        self.emailVerified = emailVerified
        self.needsAttention = needsAttention
    }
}

/// Host callbacks passed into Private Cloud account management UI surfaces.
@MainActor
public struct MobileCloudAccountUICallbacks {
    public let session: MobileCloudAccountSessionContext
    public let onUserUpdated: (_ username: String, _ email: String?, _ emailVerified: Bool) -> Void
    public let onUnauthorized: (_ code: String) -> Void
    public let onAttentionChanged: (_ needsAttention: Bool) -> Void
    public let triggerHaptic: (MobileCloudHapticKind) -> Void

    public init(
        session: MobileCloudAccountSessionContext,
        onUserUpdated: @escaping (_ username: String, _ email: String?, _ emailVerified: Bool) -> Void,
        onUnauthorized: @escaping (_ code: String) -> Void,
        onAttentionChanged: @escaping (_ needsAttention: Bool) -> Void,
        triggerHaptic: @escaping (MobileCloudHapticKind) -> Void
    ) {
        self.session = session
        self.onUserUpdated = onUserUpdated
        self.onUnauthorized = onUnauthorized
        self.onAttentionChanged = onAttentionChanged
        self.triggerHaptic = triggerHaptic
    }
}

/// Optional legal or support link exposed by the compiled Cloud extension.
public struct MobileCloudLegalLink: Identifiable, Equatable, Sendable {
    public let id: String
    public let iconName: String
    public let title: String
    public let url: URL

    public init(id: String, iconName: String, title: String, url: URL) {
        self.id = id
        self.iconName = iconName
        self.title = title
        self.url = url
    }
}

/// Pure SPI bridging optional Private Cloud login UI and account management
/// surfaces into the open-source iOS app.
///
/// Standalone / open-source builds keep `NoopMobileCloudAccountService`
/// registered (returning `false` / `nil` / `[]` for all Cloud hooks).
/// Official builds compiled with `Private/Cloud` (`ADECK_CLOUD_PRIVATE`)
/// dynamically load `AdeckCloudIOSUI` and register the private Cloud service.
@MainActor
public protocol MobileCloudAccountService: AnyObject {
    /// Whether optional Cloud sign-in and Cloud account extensions are available.
    var isAvailable: Bool { get }

    /// Default Cloud server URL when Cloud mode is available, or `nil` in standalone builds.
    var defaultCloudServerURL: String? { get }

    /// Returns `true` when `server` points to the managed Cloud service rather than a standalone server.
    func isCloudServer(_ server: String) -> Bool

    /// Builds the Cloud root login screen, or returns `nil` in standalone builds so
    /// `LoginView` renders the Standalone login screen directly.
    func makeCloudLoginRootView(context: MobileCloudLoginContext) -> AnyView?

    /// Builds the optional web-console link row for the Account profile card, or `nil`.
    func makeAccountConsoleLinkRow(forServer server: String) -> AnyView?

    /// Builds the Cloud account Sign-In & Security section,
    /// or returns `nil` for standalone accounts / standalone builds.
    func makeAccountSecuritySection(callbacks: MobileCloudAccountUICallbacks) -> AnyView?

    /// Builds the Cloud username editor sheet, or returns `nil` for standalone accounts.
    func makeAccountUsernameEditSheet(callbacks: MobileCloudAccountUICallbacks) -> AnyView?

    /// Builds an optional Settings attention banner for managed Cloud accounts, or `nil`.
    func makeSettingsAttentionBanner(callbacks: MobileCloudAccountUICallbacks) -> AnyView?

    /// Refreshes Cloud-specific account attention/profile metadata for an active Cloud session.
    func refreshAccountStatus(
        session: MobileCloudAccountSessionContext
    ) async -> MobileCloudAccountRefreshResult?

    /// Optional legal and support links surfaced in Settings for official distributed builds.
    var legalLinks: [MobileCloudLegalLink] { get }

    /// Optional Cloud-specific destructive delete-account warning copy, or `nil` for standalone copy.
    func deleteAccountWarningMessage(forServer server: String) -> String?
}

/// Default empty SPI implementation for standalone / open-source iOS builds.
@MainActor
public final class NoopMobileCloudAccountService: MobileCloudAccountService {
    public init() {}

    public var isAvailable: Bool { false }
    public var defaultCloudServerURL: String? { nil }
    public var legalLinks: [MobileCloudLegalLink] { [] }

    public func isCloudServer(_ server: String) -> Bool {
        _ = server
        return false
    }

    public func makeCloudLoginRootView(context: MobileCloudLoginContext) -> AnyView? {
        _ = context
        return nil
    }

    public func makeAccountConsoleLinkRow(forServer server: String) -> AnyView? {
        _ = server
        return nil
    }

    public func makeAccountSecuritySection(callbacks: MobileCloudAccountUICallbacks) -> AnyView? {
        _ = callbacks
        return nil
    }

    public func makeAccountUsernameEditSheet(callbacks: MobileCloudAccountUICallbacks) -> AnyView? {
        _ = callbacks
        return nil
    }

    public func makeSettingsAttentionBanner(callbacks: MobileCloudAccountUICallbacks) -> AnyView? {
        _ = callbacks
        return nil
    }

    public func refreshAccountStatus(
        session: MobileCloudAccountSessionContext
    ) async -> MobileCloudAccountRefreshResult? {
        _ = session
        return nil
    }

    public func deleteAccountWarningMessage(forServer server: String) -> String? {
        _ = server
        return nil
    }
}

/// Global registry exposing the active `MobileCloudAccountService` SPI.
@MainActor
public final class MobileCloudAccountRegistry: ObservableObject {
    public static let shared = MobileCloudAccountRegistry()

    @Published public private(set) var service: any MobileCloudAccountService =
        NoopMobileCloudAccountService()

    private init() {}

    public var isCloudAccountAvailable: Bool {
        service.isAvailable
    }

    public func register(_ service: any MobileCloudAccountService) {
        self.service = service
    }

    public func resetToOpenSourceDefault() {
        self.service = NoopMobileCloudAccountService()
    }
}
