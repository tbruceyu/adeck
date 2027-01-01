import CoreTelephony
import Foundation
import Network
import SwiftUI
import UIKit

/// Monitors iOS Wireless Data permission (especially China-mainland iPhones where
/// iOS only displays the system "Allow Wireless Data" prompt on the first outbound
/// network request) and triggers an immediate lightweight `/api/health` probe on
/// app launch so the system prompt appears before the user attempts to sign in.
@MainActor
final class MobileNetworkPermissionMonitor: ObservableObject {
    enum AccessStatus: Equatable, Sendable {
        case unknown
        case available
        case restricted
    }

    enum CellularState: Equatable, Sendable {
        case unknown
        case restricted
        case notRestricted

        init(_ state: CTCellularDataRestrictedState) {
            switch state {
            case .restricted:
                self = .restricted
            case .notRestricted:
                self = .notRestricted
            case .restrictedStateUnknown:
                self = .unknown
            @unknown default:
                self = .unknown
            }
        }
    }

    enum ProbeOutcome: Equatable, Sendable {
        case none
        case reachable
        case blockedOrOffline
        case otherFailure
    }

    @Published private(set) var status: AccessStatus = .unknown
    @Published private(set) var isProbing = false

    /// Invoked when network access transitions back to `.available` (e.g. after
    /// the user taps Allow on the system Wireless Data dialog or returns from Settings).
    var onAccessRestored: (() -> Void)?

    /// Invoked (debounced) whenever the satisfied network path changes (e.g.
    /// Wi-Fi <-> 5G handoff) or recovers from an unsatisfied/offline outage
    /// (`recoveredFromOutage == true`, even on the same interface) so active
    /// transports reset wedged sockets and reconnect promptly.
    var onNetworkPathChanged: ((_ signature: String, _ recoveredFromOutage: Bool) -> Void)?

    nonisolated(unsafe) private let cellularData = CTCellularData()
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "dev.adeck.ios.network-permission-monitor")
    private var started = false
    private var cellularState: CellularState = .unknown
    private var pathSatisfied = true
    private var lastPathSignature = ""
    private var pathChangeDebounceTask: Task<Void, Never>?
    private var lastProbeOutcome: ProbeOutcome = .none
    private var lastProbedServer: String?
    private var probeTask: Task<Void, Never>?

    init() {}

    deinit {
        cellularData.cellularDataRestrictionDidUpdateNotifier = nil
        pathMonitor.cancel()
        probeTask?.cancel()
        pathChangeDebounceTask?.cancel()
    }

    /// Pure state resolution combining `CTCellularData`, `NWPathMonitor`, and the
    /// latest `/api/health` probe outcome so WLAN-only users on Wi-Fi never see a
    /// false-positive restriction banner.
    nonisolated static func resolveStatus(
        cellularState: CellularState,
        pathSatisfied: Bool,
        probeOutcome: ProbeOutcome
    ) -> AccessStatus {
        if probeOutcome == .reachable {
            return .available
        }
        if cellularState == .restricted && (probeOutcome == .blockedOrOffline || !pathSatisfied) {
            return .restricted
        }
        if cellularState == .notRestricted && pathSatisfied {
            return .available
        }
        return .unknown
    }

    func start(server: String) {
        guard !Self.isUITestLaunch else { return }
        lastProbedServer = server

        if !started {
            started = true
            cellularState = CellularState(cellularData.restrictedState)
            cellularData.cellularDataRestrictionDidUpdateNotifier = { [weak self] newState in
                let mapped = CellularState(newState)
                Task { @MainActor [weak self] in
                    self?.handleCellularStateChange(mapped)
                }
            }
            pathMonitor.pathUpdateHandler = { [weak self] path in
                let satisfied = path.status == .satisfied
                let signature = Self.makePathSignature(path)
                Task { @MainActor [weak self] in
                    self?.handlePathChange(satisfied: satisfied, signature: signature)
                }
            }
            pathMonitor.start(queue: monitorQueue)
        }

        probe(server: server)
    }

    func handleForeground(server: String) {
        guard !Self.isUITestLaunch else { return }
        lastProbedServer = server
        if !started {
            start(server: server)
            return
        }
        cellularState = CellularState(cellularData.restrictedState)
        recomputeStatus()
        if status != .available {
            probe(server: server)
        }
    }

    func retry(server: String) {
        guard !Self.isUITestLaunch else { return }
        lastProbedServer = server
        probe(server: server)
    }

    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    /// Sends a lightweight `GET /api/health` request to trigger iOS's Wireless Data
    /// permission prompt immediately upon app entry and determine actual reachability.
    private func probe(server: String) {
        probeTask?.cancel()
        let migrated = RemoteServerDefaults.migrated(server)
        guard let baseURL = try? RemoteAPI.serverURL(migrated) else { return }
        isProbing = true
        probeTask = Task { [weak self] in
            let api = RemoteAPI(baseURL: baseURL)
            let outcome: ProbeOutcome
            do {
                try await api.probeHealth()
                outcome = .reachable
            } catch is CancellationError {
                return
            } catch {
                outcome = RemoteAPI.isNetworkPermissionOrOfflineError(error)
                    ? .blockedOrOffline
                    : .otherFailure
            }
            guard !Task.isCancelled, let self else { return }
            self.isProbing = false
            self.lastProbeOutcome = outcome
            self.cellularState = CellularState(self.cellularData.restrictedState)
            self.recomputeStatus()
        }
    }

    private func handleCellularStateChange(_ newState: CellularState) {
        let previous = cellularState
        cellularState = newState
        if newState == .notRestricted, previous != .notRestricted {
            // Permission was just granted on the iOS system dialog or in Settings.
            if lastProbeOutcome == .blockedOrOffline {
                lastProbeOutcome = .none
            }
            recomputeStatus()
            if let server = lastProbedServer {
                probe(server: server)
            }
            return
        }
        recomputeStatus()
    }

    private nonisolated static func makePathSignature(_ path: NWPath) -> String {
        guard path.status == .satisfied else { return "unsatisfied" }
        let kind: String
        if path.usesInterfaceType(.wiredEthernet) {
            kind = "wired"
        } else if path.usesInterfaceType(.wifi) {
            kind = "wifi"
        } else if path.usesInterfaceType(.cellular) {
            kind = "cellular"
        } else {
            kind = "other"
        }
        let ifaceNames = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
        return "\(kind)|\(path.isExpensive ? "exp" : "std")|\(ifaceNames)"
    }

    /// Pure decision helper determining whether a `NWPath` transition should trigger
    /// transport recovery. Covers both interface handoffs (Wi-Fi <-> 5G) and returning
    /// online after an offline/unsatisfied outage on the *same* interface.
    nonisolated static func shouldNotifyPathRecovery(
        wasUnsatisfied: Bool,
        previousSignature: String,
        newSatisfied: Bool,
        newSignature: String
    ) -> (notify: Bool, recoveredFromOutage: Bool) {
        guard newSatisfied else { return (false, false) }
        if wasUnsatisfied {
            return (true, true)
        }
        if !previousSignature.isEmpty && previousSignature != newSignature {
            return (true, false)
        }
        return (false, false)
    }

    private func handlePathChange(satisfied: Bool, signature: String) {
        let wasUnsatisfied = !pathSatisfied
        let previousSignature = lastPathSignature
        pathSatisfied = satisfied
        if satisfied {
            lastPathSignature = signature
        } else {
            pathChangeDebounceTask?.cancel()
            pathChangeDebounceTask = nil
            if lastProbeOutcome == .reachable {
                lastProbeOutcome = .none
            }
        }
        if satisfied && (wasUnsatisfied || status == .restricted) {
            if lastProbeOutcome == .blockedOrOffline {
                lastProbeOutcome = .none
            }
            recomputeStatus()
            if let server = lastProbedServer {
                probe(server: server)
            }
        } else {
            recomputeStatus()
        }
        let recovery = Self.shouldNotifyPathRecovery(
            wasUnsatisfied: wasUnsatisfied,
            previousSignature: previousSignature,
            newSatisfied: satisfied,
            newSignature: signature
        )
        if recovery.notify {
            pathChangeDebounceTask?.cancel()
            let recoveredFromOutage = recovery.recoveredFromOutage
            pathChangeDebounceTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let self, self.pathSatisfied else { return }
                self.onNetworkPathChanged?(signature, recoveredFromOutage)
            }
        }
    }

    private func recomputeStatus() {
        let previous = status
        let next = Self.resolveStatus(
            cellularState: cellularState,
            pathSatisfied: pathSatisfied,
            probeOutcome: lastProbeOutcome
        )
        if next != status {
            status = next
        }
        if previous != .available && next == .available {
            onAccessRestored?()
        }
    }

    private static var isUITestLaunch: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("-uitest") })
        #else
        return false
        #endif
    }
}

/// Compact native banner guiding the user to allow Wireless Data in iOS Settings
/// when network access is restricted on the device.
struct NetworkPermissionBannerView: View {
    let isProbing: Bool
    let onOpenSettings: () -> Void
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.warning)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Network access required")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text("Allow Adeck to use Wireless Data in Settings to sign in and connect to your remote host.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 10) {
                Button(action: onOpenSettings) {
                    Text("Open Settings")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Theme.accent)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button(action: onRetry) {
                    HStack(spacing: 5) {
                        if isProbing {
                            ProgressView()
                                .controlSize(.mini)
                        }
                        Text("Retry")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Theme.surfaceDeep)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isProbing)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.warning.opacity(0.12))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.warning.opacity(0.35), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
