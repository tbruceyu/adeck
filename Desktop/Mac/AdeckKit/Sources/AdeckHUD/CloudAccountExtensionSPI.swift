import AdeckCore
import SwiftUI

/// Authenticated session returned by an optional Cloud account extension to
/// the open-source macOS host after Cloud sign-in completes.
public struct MacCloudAuthenticatedSession: Equatable, Sendable {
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
        email: String?,
        emailVerified: Bool?,
        requiresEmailBinding: Bool?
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

/// Sign-in context passed from the open-source macOS host into an optional
/// Cloud sign-in view.
@MainActor
public struct MacCloudLoginContext {
    public let serverURL: String
    public let deviceName: String
    public let language: String
    public let completeSignIn: (_ session: MacCloudAuthenticatedSession) async -> String?

    public init(
        serverURL: String,
        deviceName: String,
        language: String,
        completeSignIn: @escaping (_ session: MacCloudAuthenticatedSession) async -> String?
    ) {
        self.serverURL = serverURL
        self.deviceName = deviceName
        self.language = language
        self.completeSignIn = completeSignIn
    }
}

/// Signed-in account snapshot passed from the open-source macOS host into
/// optional Cloud account views and status refresh hooks.
public struct MacCloudAccountSessionContext: Equatable, Sendable {
    public let server: String
    public let token: String
    public let authSessionID: String
    public let userID: String
    public let username: String
    public let email: String?
    public let emailVerified: Bool
    public let language: String

    public init(
        server: String,
        token: String,
        authSessionID: String,
        userID: String,
        username: String,
        email: String?,
        emailVerified: Bool,
        language: String
    ) {
        self.server = server
        self.token = token
        self.authSessionID = authSessionID
        self.userID = userID
        self.username = username
        self.email = email
        self.emailVerified = emailVerified
        self.language = language
    }
}

/// Account profile and attention status refresh result returned across SPI.
public struct MacCloudAccountRefreshResult: Equatable, Sendable {
    public let email: String?
    public let emailVerified: Bool
    public let needsAttention: Bool

    public init(email: String?, emailVerified: Bool, needsAttention: Bool) {
        self.email = email
        self.emailVerified = emailVerified
        self.needsAttention = needsAttention
    }
}

/// Callbacks passed from the open-source macOS host into optional Cloud
/// account management views (attention banner, linked methods, username sheet).
@MainActor
public struct MacCloudAccountUICallbacks {
    public let session: MacCloudAccountSessionContext
    public let onUserUpdated: (_ username: String, _ email: String?, _ emailVerified: Bool) -> Void
    public let onUnauthorized: (_ code: String) -> Void
    public let onAttentionChanged: (_ needsAttention: Bool) -> Void

    public init(
        session: MacCloudAccountSessionContext,
        onUserUpdated: @escaping (_ username: String, _ email: String?, _ emailVerified: Bool) -> Void,
        onUnauthorized: @escaping (_ code: String) -> Void,
        onAttentionChanged: @escaping (_ needsAttention: Bool) -> Void
    ) {
        self.session = session
        self.onUserUpdated = onUserUpdated
        self.onUnauthorized = onUnauthorized
        self.onAttentionChanged = onAttentionChanged
    }
}

/// Pure SPI bridging optional Cloud account sign-in, security settings, and
/// console actions into the open-source macOS host.
///
/// Standalone / open-source builds keep `NoopCloudAccountExtensionService`
/// registered (returning `false` / `nil` for every Cloud UI and capability).
/// Official builds compiled with `Private/Cloud` (`ADECK_CLOUD_PRIVATE`)
/// register the private implementation backed by `AdeckCloudMacUI`.
@MainActor
public protocol CloudAccountExtensionService: AnyObject {
    /// Whether optional Cloud account features are compiled into this build.
    var isAvailable: Bool { get }

    /// Default Cloud API server URL when Cloud mode is available, or `nil` in
    /// pure open-source builds.
    var defaultCloudServerURL: String? { get }

    /// Returns whether `server` points at the managed Cloud server.
    func isCloudServer(_ server: String) -> Bool

    /// Localization key for the Account settings header subtitle.
    var accountSubtitleKey: String { get }

    /// Localization key for the logout confirmation message.
    var logoutConfirmMessageKey: String { get }

    /// Builds the full Cloud sign-in panel for Settings, or `nil` when
    /// unavailable.
    func makeCloudSignInView(context: MacCloudLoginContext) -> AnyView?

    /// Builds a compact inline Cloud sign-in bar (e.g. for Daemon / Vault
    /// headers), or `nil` when unavailable.
    func makeCompactCloudSignInView(
        context: MacCloudLoginContext,
        includeOtherButton: Bool,
        showNotSignedInPrefix: Bool
    ) -> AnyView?

    /// Builds the experimental Cloud feature toggle row, or `nil` when
    /// unavailable.
    func makeExperimentalCloudToggleView(
        isEnabled: Binding<Bool>,
        requiresDaemonWarning: Bool,
        language: String
    ) -> AnyView?

    /// Builds the Cloud Console button for a signed-in server URL, or `nil`
    /// when unavailable or not a Cloud server.
    func makeAccountConsoleButton(
        forServer server: String,
        compact: Bool,
        language: String
    ) -> AnyView?

    /// Builds an optional account attention banner (e.g. unverified email), or
    /// `nil` when unavailable or not applicable.
    func makeAccountAttentionBanner(callbacks: MacCloudAccountUICallbacks) -> AnyView?

    /// Builds the Cloud account security section (`Section`), or `nil` when
    /// unavailable or not applicable (host falls back to Standalone credentials).
    func makeAccountSecuritySection(callbacks: MacCloudAccountUICallbacks) -> AnyView?

    /// Builds the Cloud username edit sheet, or `nil` when unavailable or not
    /// applicable.
    func makeAccountUsernameEditSheet(callbacks: MacCloudAccountUICallbacks) -> AnyView?

    /// Refreshes Cloud account verification/attention status for an active
    /// session, or returns `nil` when unavailable or not a Cloud server.
    func refreshAccountStatus(
        session: MacCloudAccountSessionContext
    ) async -> MacCloudAccountRefreshResult?

    /// Handles a custom URL callback if claimed by the Cloud extension.
    @discardableResult
    func handleIncomingAuthCallbackURL(
        _ callbackURL: URL,
        server: String,
        deviceName: String,
        language: String,
        completeSignIn: @escaping (MacCloudAuthenticatedSession) async -> String?
    ) -> Bool

    /// Cancels any pending Cloud browser/OAuth sign-in or link flow.
    func cancelPendingAuth()

    /// Opens the Cloud web console in the default browser when supported.
    func openCloudConsole(forServer server: String)
}

/// Default empty SPI implementation for standalone / open-source builds.
@MainActor
public final class NoopCloudAccountExtensionService: CloudAccountExtensionService {
    public init() {}

    public var isAvailable: Bool { false }
    public var defaultCloudServerURL: String? { nil }
    public func isCloudServer(_ server: String) -> Bool {
        _ = server
        return false
    }
    public var accountSubtitleKey: String { "account_subtitle_standalone" }
    public var logoutConfirmMessageKey: String { "account_logout_confirm_message_standalone" }

    public func makeCloudSignInView(context: MacCloudLoginContext) -> AnyView? {
        _ = context
        return nil
    }

    public func makeCompactCloudSignInView(
        context: MacCloudLoginContext,
        includeOtherButton: Bool,
        showNotSignedInPrefix: Bool
    ) -> AnyView? {
        _ = context
        _ = includeOtherButton
        _ = showNotSignedInPrefix
        return nil
    }

    public func makeExperimentalCloudToggleView(
        isEnabled: Binding<Bool>,
        requiresDaemonWarning: Bool,
        language: String
    ) -> AnyView? {
        _ = isEnabled
        _ = requiresDaemonWarning
        _ = language
        return nil
    }

    public func makeAccountConsoleButton(
        forServer server: String,
        compact: Bool,
        language: String
    ) -> AnyView? {
        _ = server
        _ = compact
        _ = language
        return nil
    }

    public func makeAccountAttentionBanner(callbacks: MacCloudAccountUICallbacks) -> AnyView? {
        _ = callbacks
        return nil
    }

    public func makeAccountSecuritySection(callbacks: MacCloudAccountUICallbacks) -> AnyView? {
        _ = callbacks
        return nil
    }

    public func makeAccountUsernameEditSheet(callbacks: MacCloudAccountUICallbacks) -> AnyView? {
        _ = callbacks
        return nil
    }

    public func refreshAccountStatus(
        session: MacCloudAccountSessionContext
    ) async -> MacCloudAccountRefreshResult? {
        _ = session
        return nil
    }

    @discardableResult
    public func handleIncomingAuthCallbackURL(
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

    public func cancelPendingAuth() {}

    public func openCloudConsole(forServer server: String) {
        _ = server
    }
}

/// Global registry exposing the active `CloudAccountExtensionService` SPI.
@MainActor
public final class CloudAccountExtensionRegistry: ObservableObject {
    public static let shared = CloudAccountExtensionRegistry()

    private nonisolated static let availabilityLock = NSLock()
    private nonisolated(unsafe) static var availabilityFlag = false

    /// Thread-safe snapshot of `isCloudAccountAvailable` for nonisolated callers
    /// such as static settings search catalogs.
    public nonisolated static var isCloudAccountAvailableSnapshot: Bool {
        availabilityLock.lock()
        defer { availabilityLock.unlock() }
        return availabilityFlag
    }

    private nonisolated static func setAvailabilitySnapshot(_ value: Bool) {
        availabilityLock.lock()
        availabilityFlag = value
        availabilityLock.unlock()
    }

    @Published public private(set) var service: any CloudAccountExtensionService =
        NoopCloudAccountExtensionService()

    private init() {}

    public var isCloudAccountAvailable: Bool {
        service.isAvailable
    }

    public func register(_ service: any CloudAccountExtensionService) {
        self.service = service
        Self.setAvailabilitySnapshot(service.isAvailable)
    }

    public func resetToOpenSourceDefault() {
        self.service = NoopCloudAccountExtensionService()
        Self.setAvailabilitySnapshot(false)
    }
}
