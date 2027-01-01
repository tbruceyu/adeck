import SwiftUI

struct MachinesView: View {
    @ObservedObject var store: MobileStore
    @State private var renamingDevice: RemoteDevice?
    @State private var renameDraft = ""
    @State private var deletingDevice: RemoteDevice?

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                VStack(spacing: 0) {
                    navBar
                    ScrollView {
                        LazyVStack(spacing: 16) {
                            if let error = store.error {
                                ErrorBannerView(
                                    message: error,
                                    onRetry: store.isLoadingDevices ? nil : { Task { await store.refresh() } },
                                    onDismiss: { store.error = nil }
                                )
                            }
                            if store.devices.isEmpty && !store.hasLoadedDevices {
                                ProgressView()
                                    .tint(Theme.accent)
                                    .padding(.vertical, 64)
                            } else if store.devices.isEmpty && !store.busy {
                                emptyState
                            }
                        ForEach(store.devices) { device in
                            NavigationLink {
                                TerminalScreen(store: store, device: device)
                            } label: {
                                MachineCard(device: device)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    renameDraft = device.label ?? device.name
                                    renamingDevice = device
                                } label: {
                                    Label(String(localized: "Rename Remote Host…"), systemImage: "pencil")
                                }
                                if !device.online {
                                    Button(role: .destructive) {
                                        deletingDevice = device
                                    } label: {
                                        Label(String(localized: "Remove Remote Host…"), systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                        .padding(.top, 24)
                        .padding(.bottom, 24)
                    }
                    .refreshable { await store.refresh() }
                }
            }
            .alert(
                String(localized: "Rename Remote Host"),
                isPresented: Binding(
                    get: { renamingDevice != nil },
                    set: { if !$0 { renamingDevice = nil } }
                )
            ) {
                TextField(String(localized: "Host label"), text: $renameDraft)
                Button(String(localized: "Cancel"), role: .cancel) {
                    renamingDevice = nil
                }
                Button(String(localized: "Save")) {
                    guard let target = renamingDevice else { return }
                    let draft = renameDraft
                    renamingDevice = nil
                    Task {
                        let ok = await store.updateDeviceLabel(deviceID: target.id, label: draft)
                        if ok { MobileHaptics.success() } else { MobileHaptics.error() }
                    }
                }
            } message: {
                if let hostName = renamingDevice?.host_name, !hostName.isEmpty {
                    Text("Leave empty to use the remote host's default name (\(hostName)).")
                } else {
                    Text("Leave empty to use the remote host's default name.")
                }
            }
            .alert(
                String(localized: "Remove Remote Host"),
                isPresented: Binding(
                    get: { deletingDevice != nil },
                    set: { if !$0 { deletingDevice = nil } }
                )
            ) {
                Button(String(localized: "Cancel"), role: .cancel) {
                    deletingDevice = nil
                }
                Button(String(localized: "Remove"), role: .destructive) {
                    guard let target = deletingDevice else { return }
                    deletingDevice = nil
                    Task {
                        let ok = await store.deleteDevice(deviceID: target.id)
                        if ok { MobileHaptics.success() } else { MobileHaptics.error() }
                    }
                }
            } message: {
                Text("Remove \(deletingDevice?.name ?? String(localized: "this remote host")) from your account? You can re-register it anytime by signing in again on that host.")
            }
        }
    }

    private var navBar: some View {
        ZStack {
            Theme.surface
            Rectangle()
                .fill(Theme.border)
                .frame(height: 1)
                .frame(maxHeight: .infinity, alignment: .bottom)
            Text("Remote Hosts")
                .font(.system(size: 25, weight: .bold))
                .foregroundStyle(Theme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
        }
        .frame(height: 76)
    }

    private var errorBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.danger)
            VStack(alignment: .leading, spacing: 4) {
                Text(store.error ?? "")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textPrimary)
                Button(String(localized: "Retry")) { Task { await store.refresh() } }
                    .font(.system(size: 13, weight: .semibold))
                    .tint(Theme.accent)
            }
            Spacer()
        }
        .padding(14)
        .card(fill: Theme.surface, cornerRadius: Theme.controlRadius)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "rectangle.stack.badge.plus")
                .font(.system(size: 40))
                .foregroundStyle(Theme.textTertiary)
            Text("No registered remote hosts")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            Text("Log in with the same account on your remote host and enable remote access.")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
        .padding(.horizontal, 24)
    }
}

private struct MachineCard: View {
    let device: RemoteDevice

    var body: some View {
        HStack(spacing: 14) {
            icon
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Text(device.name)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(device.online ? Theme.textPrimary : Theme.offlineText)
                        .lineLimit(1)
                    if device.online {
                        Circle()
                            .fill(Theme.success)
                            .frame(width: 9, height: 9)
                    }
                }
                Text(subtitle)
                    .font(.system(size: 14))
                    .foregroundStyle(device.online ? Theme.textSecondary : Theme.offlineTextSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(spacing: 10) {
                if device.online { loadBadge }
                connectBadge
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(16)
        .frame(minHeight: 88)
        .card(
            fill: device.online ? Theme.surface : Theme.offlineFill,
            stroke: device.online ? Theme.border : Theme.offlineBorder
        )
    }

    private var icon: some View {
        IconTile(
            systemName: "server.rack",
            size: 48,
            cornerRadius: 14,
            color: device.online ? Theme.accent : Theme.textTertiary,
            fill: device.online ? Theme.surfaceRaised : Theme.offlineIcon
        )
    }

    private var loadBadge: some View {
        HStack(spacing: 5) {
            Image(systemName: "terminal")
                .font(.system(size: 10, weight: .semibold))
            Text("\(device.terminal_count)")
                .font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(Theme.success)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Theme.surfaceDeep)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Theme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var connectBadge: some View {
        HStack(spacing: 5) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 10, weight: .semibold))
            Text("Connect")
                .font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(device.online ? Theme.success : Theme.textTertiary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Theme.surfaceDeep)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(device.online ? Theme.success.opacity(0.4) : Theme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let isoStandardFormatter = ISO8601DateFormatter()

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    private var subtitle: String {
        if device.online { return String(localized: "Online now") }
        guard let date = Self.isoFractionalFormatter.date(from: device.last_seen)
            ?? Self.isoStandardFormatter.date(from: device.last_seen) else {
            return String(localized: "Offline")
        }
        return String(localized: "Last seen \(Self.relativeFormatter.localizedString(for: date, relativeTo: Date()))")
    }
}
