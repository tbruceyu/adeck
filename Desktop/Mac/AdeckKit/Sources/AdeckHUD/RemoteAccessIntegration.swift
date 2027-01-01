import Combine
import Foundation

public struct RemoteUsernameAvailability: Equatable, Sendable {
    public let username: String
    public let valid: Bool
    public let available: Bool
    public let isCurrent: Bool
    public let reason: String?

    public init(
        username: String,
        valid: Bool,
        available: Bool,
        isCurrent: Bool,
        reason: String?
    ) {
        self.username = username
        self.valid = valid
        self.available = available
        self.isCurrent = isCurrent
        self.reason = reason
    }
}

public struct RemoteAccountSession: Identifiable, Equatable, Sendable {
    public let id: String
    public let deviceName: String
    public let platform: String
    public let lastSeen: String
    public let isCurrent: Bool

    public init(id: String, deviceName: String, platform: String, lastSeen: String, isCurrent: Bool) {
        self.id = id
        self.deviceName = deviceName
        self.platform = platform
        self.lastSeen = lastSeen
        self.isCurrent = isCurrent
    }
}

@MainActor
public final class RemoteAccessIntegration: ObservableObject {
    @Published public private(set) var serverURL = ""
    @Published public private(set) var standaloneMode = false
    @Published public private(set) var registrationEnabled = true
    @Published public private(set) var username = ""
    @Published public private(set) var signedIn = false
    @Published public private(set) var connected = false
    @Published public private(set) var enabled = false
    @Published public private(set) var deviceLabel = ""
    @Published public private(set) var defaultDeviceName = ""
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var email: String?
    @Published public private(set) var emailVerified = false
    @Published public private(set) var hasPassword = false
    @Published public private(set) var accountNeedsAttention = false
    @Published public private(set) var activeSessions: [RemoteAccountSession] = []
    @Published public private(set) var isLoadingAccountDetails = false
    @Published public private(set) var accountDetailsError: String?
    @Published public private(set) var e2eeKeyFingerprint: String?

    public var setServerURL: ((String) -> Void)?
    public var setStandaloneMode: ((Bool) -> Void)?
    public var login: ((String, String) async -> Void)?
    public var refreshServerCapabilities: (() async -> Void)?
    public var refreshAccountDetails: (() async -> Void)?
    public var checkUsernameAvailability: ((String) async -> RemoteUsernameAvailability?)?
    public var updateAccountCredentials: ((String?, String?, String?) async -> String?)?
    public var revokeSession: ((String) async -> Bool)?
    public var register: ((String, String) async -> Bool)?
    public var setEnabled: ((Bool) -> Void)?
    public var setDeviceLabel: ((String) async -> Bool)?
    public var logout: (() async -> Void)?

    // Optional external Cloud account SPI hooks supplied by the host controller.
    public var completeExternalSignIn: ((MacCloudAuthenticatedSession) async -> String?)?
    public var sessionContextProvider: ((_ language: String) -> MacCloudAccountSessionContext?)?
    public var applyExternalProfileUpdate: ((_ username: String, _ email: String?, _ emailVerified: Bool) -> Void)?
    public var setAccountAttention: ((Bool) -> Void)?
    public var handleExternalUnauthorized: ((String) -> Void)?

    public var effectiveDeviceLabel: String {
        let trimmed = deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultDeviceName : trimmed
    }

    public init() {}

    public func updateServerURL(_ serverURL: String) {
        self.serverURL = serverURL
    }

    public func updateStandaloneMode(_ standaloneMode: Bool) {
        if self.standaloneMode != standaloneMode {
            self.standaloneMode = standaloneMode
        }
    }

    public func updateRegistrationEnabled(_ registrationEnabled: Bool) {
        if self.registrationEnabled != registrationEnabled {
            self.registrationEnabled = registrationEnabled
        }
    }

    public func updateAccountAttention(_ needsAttention: Bool) {
        if self.accountNeedsAttention != needsAttention {
            self.accountNeedsAttention = needsAttention
        }
    }

    public func updateAccountDetails(
        email: String? = nil,
        emailVerified: Bool = false,
        hasPassword: Bool,
        sessions: [RemoteAccountSession],
        isLoading: Bool,
        errorMessage: String?
    ) {
        if self.email != email {
            self.email = email
        }
        if self.emailVerified != emailVerified {
            self.emailVerified = emailVerified
        }
        if self.hasPassword != hasPassword {
            self.hasPassword = hasPassword
        }
        if self.activeSessions != sessions {
            self.activeSessions = sessions
        }
        if self.isLoadingAccountDetails != isLoading {
            self.isLoadingAccountDetails = isLoading
        }
        if self.accountDetailsError != errorMessage {
            self.accountDetailsError = errorMessage
        }
    }

    public func updateE2EEKeyFingerprint(_ fingerprint: String?) {
        if self.e2eeKeyFingerprint != fingerprint {
            self.e2eeKeyFingerprint = fingerprint
        }
    }

    public func clearAccountDetails() {
        updateAccountDetails(
            email: nil,
            emailVerified: false,
            hasPassword: false,
            sessions: [],
            isLoading: false,
            errorMessage: nil
        )
        updateAccountAttention(false)
    }

    public func update(
        username: String,
        signedIn: Bool,
        connected: Bool,
        enabled: Bool,
        errorMessage: String?,
        deviceLabel: String? = nil,
        defaultDeviceName: String? = nil
    ) {
        self.username = username
        self.signedIn = signedIn
        self.connected = connected
        self.enabled = enabled
        self.errorMessage = errorMessage
        if let deviceLabel {
            self.deviceLabel = deviceLabel
        }
        if let defaultDeviceName {
            self.defaultDeviceName = defaultDeviceName
        }
    }
}
