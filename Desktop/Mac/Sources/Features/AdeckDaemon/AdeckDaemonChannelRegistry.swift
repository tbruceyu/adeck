#if os(macOS)
import AdeckHUD
import Combine
import SwiftUI

/// Stable identifiers for every AdeckDaemon remote/messaging channel.
enum AdeckDaemonChannelID: String, CaseIterable, Identifiable, Hashable, Sendable {
    case mobileApp
    case feishu
    case weChat

    var id: String { rawValue }
}

/// Normalized connection state shared across all AdeckDaemon channels.
enum AdeckDaemonChannelConnectionStatus: Equatable, Sendable {
    case connected(detail: String?)
    case connecting(detail: String?)
    case error(String)
    case disabled
    case unconfigured

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }

    var isError: Bool {
        if case .error = self { return true }
        return false
    }

    var isVisibleInTitlebar: Bool {
        switch self {
        case .connected, .connecting, .error: true
        case .disabled, .unconfigured: false
        }
    }

    var color: Color {
        switch self {
        case .connected: .green
        case .connecting: .orange
        case .error: .red
        case .disabled, .unconfigured: .secondary
        }
    }
}

/// UI metadata and live status snapshot for a single channel row in the AdeckDaemon hub.
struct AdeckDaemonChannelDescriptor: Identifiable, Equatable {
    let id: AdeckDaemonChannelID
    let title: String
    let subtitle: String
    let icon: String
    let compactIcon: String
    let tintColor: Color
    let status: AdeckDaemonChannelConnectionStatus
    let statusSummary: String
    let isProcessing: Bool

    init(
        id: AdeckDaemonChannelID,
        title: String,
        subtitle: String,
        icon: String,
        compactIcon: String,
        tintColor: Color,
        status: AdeckDaemonChannelConnectionStatus,
        statusSummary: String,
        isProcessing: Bool = false
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.compactIcon = compactIcon
        self.tintColor = tintColor
        self.status = status
        self.statusSummary = statusSummary
        self.isProcessing = isProcessing
    }
}

/// Aggregate health & activity state shown by the top-right AdeckDaemon entry button.
enum AdeckDaemonAggregateStatus: Equatable, Sendable {
    case busy
    case connected(Int)
    case connecting
    case error
    case idle

    var color: Color {
        switch self {
        case .busy: AdeckHighlight.foreground
        case .connected: .green
        case .connecting: .orange
        case .error: .red
        case .idle: .secondary
        }
    }

    var shouldPulse: Bool {
        switch self {
        case .busy, .connecting: true
        case .connected, .error, .idle: false
        }
    }
}

/// Top-level tabs inside Settings → Bots (`AdeckDaemon`).
enum AdeckDaemonSettingsTab: String, CaseIterable, Identifiable, Sendable {
    case channels
    case schedules
    case runtime
    case vault

    var id: String { rawValue }
}

/// Aggregates live status across the headless Rust AdeckDaemon engine + Mobile Remote Access
/// + Rust-managed bot channels (Feishu CLI, WeChat Claw), and coordinates Settings deep links.
@MainActor
final class AdeckDaemonHubStatus: ObservableObject {
    static let shared = AdeckDaemonHubStatus()

    @Published private(set) var channels: [AdeckDaemonChannelDescriptor] = []
    @Published private(set) var aggregateStatus: AdeckDaemonAggregateStatus = .idle
    @Published private(set) var connectedChannelCount: Int = 0
    @Published private(set) var isAdeckDaemonBusy: Bool = false
    @Published private(set) var managedTerminalCount: Int = 0

    @Published var selectedSettingsTab: AdeckDaemonSettingsTab = .channels
    @Published var expandedChannelID: AdeckDaemonChannelID?

    private var cancellables: Set<AnyCancellable> = []

    private init() {
        RemoteAccessController.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.recompute() }
            .store(in: &cancellables)

        AdeckDaemonStore.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.recompute() }
            .store(in: &cancellables)

        AdeckDaemonSupervisor.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.recompute() }
            .store(in: &cancellables)

        AdeckDaemonFeishuSetupController.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.recompute() }
            .store(in: &cancellables)

        recompute()
    }

    func updateManagedTerminalCount(_ count: Int) {
        guard managedTerminalCount != count else { return }
        managedTerminalCount = count
        recompute()
    }

    func openSettings(
        tab: AdeckDaemonSettingsTab = .channels,
        channel: AdeckDaemonChannelID? = nil
    ) {
        selectedSettingsTab = tab
        if let channel {
            expandedChannelID = channel
        }
        AdeckHUDManager.shared.showAdeckDaemonSettings()
    }

    var titlebarChannels: [AdeckDaemonChannelDescriptor] {
        Self.titlebarChannels(from: channels)
    }

    var tooltipSummary: String {
        Self.makeTooltipSummary(
            isBusy: isAdeckDaemonBusy,
            managedTerminalCount: managedTerminalCount,
            channels: channels
        )
    }

    nonisolated static func titlebarChannels(
        from channels: [AdeckDaemonChannelDescriptor]
    ) -> [AdeckDaemonChannelDescriptor] {
        channels.filter { $0.status.isVisibleInTitlebar }
    }

    nonisolated static func makeTooltipSummary(
        isBusy: Bool,
        managedTerminalCount: Int,
        channels: [AdeckDaemonChannelDescriptor]
    ) -> String {
        var parts: [String] = []
        if isBusy {
            if managedTerminalCount > 0 {
                parts.append(String(localized: "Running (\(managedTerminalCount) workers)"))
            } else {
                parts.append(String(localized: "Running in background"))
            }
        }
        let processingNames = channels.filter(\.isProcessing).map(\.title)
        if !processingNames.isEmpty {
            parts.append(String(localized: "Processing: \(processingNames.joined(separator: ", "))"))
        }
        let connectedNames = channels.filter { $0.status.isConnected }.map(\.title)
        if !connectedNames.isEmpty {
            parts.append(String(localized: "Connected: \(connectedNames.joined(separator: ", "))"))
        }
        let connectingNames = channels.filter { $0.status.isConnecting }.map(\.title)
        if !connectingNames.isEmpty {
            parts.append(String(localized: "Connecting: \(connectingNames.joined(separator: ", "))"))
        }
        let errorNames = channels.filter { $0.status.isError }.map(\.title)
        if !errorNames.isEmpty {
            parts.append(String(localized: "Attention needed: \(errorNames.joined(separator: ", "))"))
        }
        if parts.isEmpty {
            parts.append(String(localized: "Open Bots"))
        }
        return String(localized: "AdeckDaemon — \(parts.joined(separator: " · "))")
    }

    nonisolated static func computeAggregate(
        isBusy: Bool,
        channelStatuses: [AdeckDaemonChannelConnectionStatus]
    ) -> AdeckDaemonAggregateStatus {
        if isBusy { return .busy }
        let connectedCount = channelStatuses.filter(\.isConnected).count
        if connectedCount > 0 { return .connected(connectedCount) }
        if channelStatuses.contains(where: \.isConnecting) { return .connecting }
        if channelStatuses.contains(where: \.isError) { return .error }
        return .idle
    }

    private func recompute() {
        let store = AdeckDaemonStore.shared
        let descriptors = [
            makeMobileAppDescriptor(),
            makeFeishuDescriptor(),
            makeRustBotDescriptor(
                id: .weChat,
                kind: "wechat_claw",
                title: String(localized: "WeChat"),
                subtitle: String(localized: "Bind a WeChat Claw bot by QR code in Adeck Daemon"),
                icon: "bubble.left.and.bubble.right.fill",
                tintColor: .green
            ),
        ]
        let busy = store.isRunning
            || store.isSubmitting
            || managedTerminalCount > 0
            || descriptors.contains(where: \.isProcessing)
        let statuses = descriptors.map(\.status)
        let connectedCount = statuses.filter(\.isConnected).count
        let aggregate = Self.computeAggregate(isBusy: busy, channelStatuses: statuses)

        if isAdeckDaemonBusy != busy { isAdeckDaemonBusy = busy }
        if channels != descriptors { channels = descriptors }
        if connectedChannelCount != connectedCount { connectedChannelCount = connectedCount }
        if aggregateStatus != aggregate { aggregateStatus = aggregate }
    }

    private func makeMobileAppDescriptor() -> AdeckDaemonChannelDescriptor {
        let remote = RemoteAccessController.shared
        let status: AdeckDaemonChannelConnectionStatus
        let summary: String

        if !remote.signedIn {
            status = .unconfigured
            summary = String(localized: "Not signed in")
        } else if !remote.enabled {
            status = .disabled
            summary = String(localized: "Disabled")
        } else if remote.connected {
            let detail = remote.username.isEmpty ? nil : remote.username
            status = .connected(detail: detail)
            summary = detail.map { String(localized: "Connected · \($0)") }
                ?? String(localized: "Connected")
        } else if let error = remote.error, !error.isEmpty {
            status = .error(error)
            summary = String(localized: "Disconnected")
        } else {
            status = .connecting(detail: nil)
            summary = String(localized: "Connecting")
        }

        return AdeckDaemonChannelDescriptor(
            id: .mobileApp,
            title: String(localized: "Adeck Mobile App"),
            subtitle: String(localized: "Control terminals and Bots remotely from your iPhone"),
            icon: "iphone.radiowaves.left.and.right",
            compactIcon: "iphone",
            tintColor: AdeckHighlight.foreground,
            status: status,
            statusSummary: summary,
            isProcessing: remote.isMobileProcessing
        )
    }

    private func makeFeishuDescriptor() -> AdeckDaemonChannelDescriptor {
        let feishu = AdeckDaemonFeishuSetupController.shared
        let matching = AdeckDaemonStore.shared.daemonChannels.filter { $0.kind == "feishu_cli" }
        let botName = feishu.displayBotName
        let status: AdeckDaemonChannelConnectionStatus
        let summary: String

        if feishu.qrSetupState.isInProgress {
            status = .connecting(detail: botName)
            summary = String(localized: "Setting up…")
        } else if let connected = matching.first(where: { $0.enabled && $0.status == "connected" }) {
            let label = botName ?? connected.displayBotName
            status = .connected(detail: label)
            summary = String(localized: "Connected · \(label)")
        } else if let errored = matching.first(where: { $0.enabled && $0.status.hasPrefix("error:") }) {
            let detail = errored.status
                .replacingOccurrences(of: "error:", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            status = .error(detail)
            summary = String(localized: "Disconnected")
        } else if let active = matching.first(where: \.enabled) {
            let label = botName ?? active.displayBotName
            status = .connecting(detail: label)
            summary = label.isEmpty
                ? String(localized: "Connecting")
                : String(localized: "Connecting · \(label)")
        } else if !matching.isEmpty {
            status = .disabled
            summary = botName.map { String(localized: "Disabled · \($0)") }
                ?? String(localized: "Disabled")
        } else if let botName, !botName.isEmpty {
            status = .disabled
            summary = String(localized: "Ready · \(botName)")
        } else {
            status = .unconfigured
            summary = String(localized: "Not configured")
        }

        return AdeckDaemonChannelDescriptor(
            id: .feishu,
            title: String(localized: "Feishu / Lark Bot"),
            subtitle: String(localized: "Chat with Bots in Feishu DMs or @mention in group threads"),
            icon: "paperplane.fill",
            compactIcon: "paperplane.fill",
            tintColor: .teal,
            status: status,
            statusSummary: summary,
            isProcessing: false
        )
    }

    private func makeRustBotDescriptor(
        id: AdeckDaemonChannelID,
        kind: String,
        title: String,
        subtitle: String,
        icon: String,
        tintColor: Color
    ) -> AdeckDaemonChannelDescriptor {
        let matching = AdeckDaemonStore.shared.daemonChannels.filter { $0.kind == kind }
        let status: AdeckDaemonChannelConnectionStatus
        let summary: String

        if matching.isEmpty {
            status = .unconfigured
            summary = String(localized: "Not configured")
        } else if let connected = matching.first(where: { $0.enabled && $0.status == "connected" }) {
            let label = connected.displayBotName
            status = .connected(detail: label)
            summary = String(localized: "Connected · \(label)")
        } else if let errored = matching.first(where: { $0.enabled && $0.status.hasPrefix("error:") }) {
            let detail = errored.status
                .replacingOccurrences(of: "error:", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            status = .error(detail)
            summary = String(localized: "Disconnected")
        } else if let active = matching.first(where: \.enabled) {
            status = .connecting(detail: active.displayBotName)
            summary = String(localized: "Connecting")
        } else {
            status = .disabled
            summary = String(localized: "Disabled")
        }

        return AdeckDaemonChannelDescriptor(
            id: id,
            title: title,
            subtitle: subtitle,
            icon: icon,
            compactIcon: icon,
            tintColor: tintColor,
            status: status,
            statusSummary: summary,
            isProcessing: false
        )
    }
}

#endif
