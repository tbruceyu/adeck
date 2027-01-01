import AppKit
import Combine
import Foundation
import SwiftUI

/// Sync lifecycle phase projected across the Cloud Sync SPI.
public enum MacCloudSyncPhase: String, Equatable, Sendable {
    case unconfigured
    case idle
    case syncing
    case synced
    case error
}

/// Active upload progress projected across the Cloud Sync SPI.
public struct MacCloudSyncProgress: Equatable, Sendable {
    public let totalSessions: Int
    public let completedSessions: Int
    public let currentProject: String?

    public init(
        totalSessions: Int,
        completedSessions: Int,
        currentProject: String?
    ) {
        self.totalSessions = totalSessions
        self.completedSessions = completedSessions
        self.currentProject = currentProject
    }
}

/// Canonical project entry shown in the Cloud upload whitelist picker.
public struct MacCloudSyncProjectItem: Identifiable, Equatable, Sendable {
    public var id: String { path }
    public let path: String
    public let displayName: String
    public let abbreviatedPath: String
    public let exists: Bool
    public let whitelisted: Bool
    public let sessionCount: Int
    public let uploadedSessionCount: Int
    public let pendingSessionCount: Int
    public let providers: [String]

    public init(
        path: String,
        displayName: String,
        abbreviatedPath: String,
        exists: Bool,
        whitelisted: Bool,
        sessionCount: Int,
        uploadedSessionCount: Int,
        pendingSessionCount: Int,
        providers: [String]
    ) {
        self.path = path
        self.displayName = displayName
        self.abbreviatedPath = abbreviatedPath
        self.exists = exists
        self.whitelisted = whitelisted
        self.sessionCount = sessionCount
        self.uploadedSessionCount = uploadedSessionCount
        self.pendingSessionCount = pendingSessionCount
        self.providers = providers
    }
}

/// Immutable state snapshot pushed from the host app's local daemon store into
/// the optional Private Cloud Sync UI.
public struct MacCloudSyncSnapshot: Equatable, Sendable {
    public let daemonReachable: Bool
    public let isSignedIn: Bool
    public let username: String
    public let syncPhase: MacCloudSyncPhase
    public let isSyncing: Bool
    public let isLoadingProjects: Bool
    public let isUpdatingWhitelist: Bool
    public let syncRevision: Int
    public let lastSyncedRelativeLabel: String?
    public let lastError: String?
    public let progress: MacCloudSyncProgress?
    public let autoSyncEnabled: Bool
    public let whitelistedProjectsCount: Int
    public let uploadedSessionsCount: Int
    public let pendingSessionsCount: Int
    public let projects: [MacCloudSyncProjectItem]

    public init(
        daemonReachable: Bool = false,
        isSignedIn: Bool = false,
        username: String = "",
        syncPhase: MacCloudSyncPhase = .unconfigured,
        isSyncing: Bool = false,
        isLoadingProjects: Bool = false,
        isUpdatingWhitelist: Bool = false,
        syncRevision: Int = 0,
        lastSyncedRelativeLabel: String? = nil,
        lastError: String? = nil,
        progress: MacCloudSyncProgress? = nil,
        autoSyncEnabled: Bool = true,
        whitelistedProjectsCount: Int = 0,
        uploadedSessionsCount: Int = 0,
        pendingSessionsCount: Int = 0,
        projects: [MacCloudSyncProjectItem] = []
    ) {
        self.daemonReachable = daemonReachable
        self.isSignedIn = isSignedIn
        self.username = username
        self.syncPhase = syncPhase
        self.isSyncing = isSyncing
        self.isLoadingProjects = isLoadingProjects
        self.isUpdatingWhitelist = isUpdatingWhitelist
        self.syncRevision = syncRevision
        self.lastSyncedRelativeLabel = lastSyncedRelativeLabel
        self.lastError = lastError
        self.progress = progress
        self.autoSyncEnabled = autoSyncEnabled
        self.whitelistedProjectsCount = whitelistedProjectsCount
        self.uploadedSessionsCount = uploadedSessionsCount
        self.pendingSessionsCount = pendingSessionsCount
        self.projects = projects
    }
}

/// Observable host-to-extension bridge decoupling Cloud Sync UI from host-app
/// singletons (`PersonalAIVaultService`, `AdeckDaemonSupervisor`, `RemoteAccessController`).
@MainActor
public final class MacCloudSyncStoreBridge: ObservableObject {
    @Published public var snapshot: MacCloudSyncSnapshot
    public var languageProvider: () -> String
    public var isFeatureEnabled: () -> Bool
    public var syncNow: (_ forceUpload: Bool) async -> Void
    public var refresh: (_ forceProjects: Bool) async -> Void
    public var setProjectWhitelisted: (_ path: String, _ whitelisted: Bool) async -> Void
    public var setAutoSyncEnabled: (_ enabled: Bool) -> Void
    public var startDaemon: () async -> Void
    public var openCloudWorkspace: () -> Void

    public init(
        snapshot: MacCloudSyncSnapshot = MacCloudSyncSnapshot(),
        languageProvider: @escaping () -> String = { AdeckAppLanguage.loadAndMigrate().rawValue },
        isFeatureEnabled: @escaping () -> Bool = { false },
        syncNow: @escaping (_ forceUpload: Bool) async -> Void = { _ in },
        refresh: @escaping (_ forceProjects: Bool) async -> Void = { _ in },
        setProjectWhitelisted: @escaping (_ path: String, _ whitelisted: Bool) async -> Void = { _, _ in },
        setAutoSyncEnabled: @escaping (_ enabled: Bool) -> Void = { _ in },
        startDaemon: @escaping () async -> Void = {},
        openCloudWorkspace: @escaping () -> Void = {}
    ) {
        self.snapshot = snapshot
        self.languageProvider = languageProvider
        self.isFeatureEnabled = isFeatureEnabled
        self.syncNow = syncNow
        self.refresh = refresh
        self.setProjectWhitelisted = setProjectWhitelisted
        self.setAutoSyncEnabled = setAutoSyncEnabled
        self.startDaemon = startDaemon
        self.openCloudWorkspace = openCloudWorkspace
    }
}

/// Pure SPI bridging optional macOS Cloud Sync titlebar status, floating sync
/// popover, and project upload whitelist picker into the open-source host.
///
/// Standalone / open-source builds keep `NoopCloudSyncExtensionService`
/// registered so zero Cloud Sync UI is compiled into or rendered by the host.
@MainActor
public protocol CloudSyncExtensionService: AnyObject {
    /// Whether optional Cloud Sync UI is compiled into this build.
    var isAvailable: Bool { get }

    /// Builds the titlebar Cloud Sync status capsule and floating popover trigger.
    func makeTitlebarSyncButton(
        bridge: MacCloudSyncStoreBridge,
        isMainWindow: Bool
    ) -> AnyView?

    /// Builds the reusable Project Upload Whitelist picker for Settings / Cloud Hub.
    func makeProjectWhitelistSection(
        bridge: MacCloudSyncStoreBridge,
        searchQuery: Binding<String>,
        compact: Bool,
        maxListHeight: CGFloat
    ) -> AnyView?

    /// Dismisses the floating titlebar sync popover if anchored to `hostWindow`.
    func dismissTitlebarPanel(for hostWindow: NSWindow)

    /// Dismisses any visible floating titlebar sync popover.
    func dismissTitlebarPanel(restoreFocus: Bool)
}

/// Default empty SPI implementation for standalone / open-source builds.
@MainActor
public final class NoopCloudSyncExtensionService: CloudSyncExtensionService {
    public init() {}

    public var isAvailable: Bool { false }

    public func makeTitlebarSyncButton(
        bridge: MacCloudSyncStoreBridge,
        isMainWindow: Bool
    ) -> AnyView? {
        _ = bridge
        _ = isMainWindow
        return nil
    }

    public func makeProjectWhitelistSection(
        bridge: MacCloudSyncStoreBridge,
        searchQuery: Binding<String>,
        compact: Bool,
        maxListHeight: CGFloat
    ) -> AnyView? {
        _ = bridge
        _ = searchQuery
        _ = compact
        _ = maxListHeight
        return nil
    }

    public func dismissTitlebarPanel(for hostWindow: NSWindow) {
        _ = hostWindow
    }

    public func dismissTitlebarPanel(restoreFocus: Bool) {
        _ = restoreFocus
    }
}

/// Global registry exposing the active `CloudSyncExtensionService` SPI.
@MainActor
public final class CloudSyncExtensionRegistry: ObservableObject {
    public static let shared = CloudSyncExtensionRegistry()

    @Published public private(set) var service: any CloudSyncExtensionService =
        NoopCloudSyncExtensionService()

    private init() {}

    public var isCloudSyncAvailable: Bool {
        service.isAvailable
    }

    public func register(_ service: any CloudSyncExtensionService) {
        self.service = service
    }

    public func resetToOpenSourceDefault() {
        self.service = NoopCloudSyncExtensionService()
    }
}
