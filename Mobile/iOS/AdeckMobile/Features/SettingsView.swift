import AdeckMobileCloudBridge
import SwiftUI

enum SettingsSubpage: Hashable {
    case account
    case terminal
    case storage
    case licenses
}

struct SettingsView: View {
    @ObservedObject var store: MobileStore
    @ObservedObject private var cloudAccountRegistry = MobileCloudAccountRegistry.shared
    var showsBackButton = false
    @State private var logoutTarget: StoredAccount?
    @State private var loggingOut = false
    @State private var imageCacheBytes: Int64 = 0
    @State private var sessionCacheStats: MobileSessionCacheStats = .empty

    private var cloudAccountCallbacks: MobileCloudAccountUICallbacks? {
        guard let sessionContext = store.activeCloudAccountSessionContext else { return nil }
        let accountID = sessionContext.accountID
        return MobileCloudAccountUICallbacks(
            session: sessionContext,
            onUserUpdated: { [weak store] username, email, emailVerified in
                store?.applyExternalAccountProfileUpdate(
                    accountID: accountID,
                    username: username,
                    email: email,
                    emailVerified: emailVerified
                )
            },
            onUnauthorized: { [weak store] code in
                store?.handleExternalUnauthorized(accountID: accountID, code: code)
            },
            onAttentionChanged: { [weak store] needsAttention in
                store?.setAccountAttention(needsAttention, for: accountID)
            },
            triggerHaptic: { kind in
                switch kind {
                case .success:
                    MobileHaptics.success()
                case .error:
                    MobileHaptics.error()
                }
            }
        )
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                if let notice = store.accountNotice {
                    AccountNoticeBanner(message: notice) {
                        store.dismissAccountNotice()
                    }
                }
                if let error = store.error {
                    ErrorBannerView(
                        message: error,
                        onDismiss: { store.error = nil }
                    )
                }

                accountHeroCard
                appearanceSection
                SettingsConnectionSection(store: store, deviceChannel: store.deviceChannel)
                preferencesSection
                logoutSection
                versionFooter
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 32)
        }
        .background(Theme.groupedBg.ignoresSafeArea())
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .navigationDestination(for: SettingsSubpage.self) { subpage in
            switch subpage {
            case .account:
                AccountSettingsView(store: store)
            case .terminal:
                TerminalSettingsView(store: store)
            case .storage:
                StorageSettingsView(
                    store: store,
                    imageCacheBytes: $imageCacheBytes,
                    sessionCacheStats: $sessionCacheStats
                )
            case .licenses:
                OpenSourceLicensesView()
            }
        }
        .task(id: store.activeAccountID) {
            if store.activeAccountID != nil {
                await store.refreshAccountDetails()
            }
            await refreshCacheStats()
        }
        .onAppear {
            Task { await refreshCacheStats() }
        }
        .alert(
            logoutAlertTitle,
            isPresented: Binding(
                get: { logoutTarget != nil },
                set: { if !$0 { logoutTarget = nil } }
            )
        ) {
            Button(String(localized: "Cancel"), role: .cancel) {
                logoutTarget = nil
            }
            Button(String(localized: "Log out"), role: .destructive) {
                guard let target = logoutTarget, !loggingOut else { return }
                logoutTarget = nil
                loggingOut = true
                Task {
                    await store.logout(accountID: target.id)
                    loggingOut = false
                }
            }
        } message: {
            Text(logoutAlertMessage)
        }
    }

    // MARK: - Account Hero (Single Account Entry)

    private var accountHeroCard: some View {
        SettingsCard {
            VStack(spacing: 0) {
                NavigationLink(value: SettingsSubpage.account) {
                    HStack(spacing: 14) {
                        if let account = store.activeAccount {
                            AccountAvatarBadge(account: account, size: 48)
                        } else {
                            Circle()
                                .fill(Theme.surfaceRaised)
                                .frame(width: 48, height: 48)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(usernameDisplay)
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                                if store.isActiveAccountStandalone {
                                    Text("Standalone")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(Theme.accentForeground)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Theme.accent.opacity(0.12))
                                        .clipShape(Capsule())
                                }
                            }

                            Text(serverDisplay)
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 8) {
                            if store.accountNeedsAttention {
                                Circle()
                                    .fill(Theme.warning)
                                    .frame(width: 7, height: 7)
                            }
                            if store.accounts.count > 1 {
                                Text(String(format: String(localized: "%lld accounts"), Int64(store.accounts.count)))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Theme.textSecondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Theme.surfaceDeep)
                                    .clipShape(Capsule())
                            }
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Theme.textTertiary.opacity(0.75))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SettingsRowButtonStyle())

                if let callbacks = cloudAccountCallbacks,
                   let attentionBanner = cloudAccountRegistry.service.makeSettingsAttentionBanner(callbacks: callbacks) {
                    attentionBanner
                }
            }
        }
    }

    // MARK: - Appearance

    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            SettingsSectionHeader(title: "Appearance")

            SettingsCard {
                SettingsSegmentedControl(
                    options: MobileAppearanceMode.allCases,
                    selection: $store.appearanceMode,
                    title: { $0.displayName },
                    icon: { mode in
                        switch mode {
                        case .system: "circle.lefthalf.filled"
                        case .light: "sun.max"
                        case .dark: "moon"
                        }
                    }
                )
                .padding(10)
            }
        }
    }

    // MARK: - Preferences

    private var preferencesSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            SettingsSectionHeader(title: "Preferences")

            SettingsCard {
                VStack(spacing: 0) {
                    NavigationLink(value: SettingsSubpage.terminal) {
                        SettingsNavRow(
                            icon: "terminal",
                            iconColor: Theme.textPrimary,
                            iconFill: Theme.surfaceDeep,
                            title: "Terminal",
                            detail: terminalSummary
                        )
                    }
                    .buttonStyle(SettingsRowButtonStyle())

                    SettingsHairline(leadingInset: 56)

                    NavigationLink(value: SettingsSubpage.storage) {
                        SettingsNavRow(
                            icon: "internaldrive",
                            iconColor: Theme.accentForeground,
                            iconFill: Theme.accent.opacity(0.12),
                            title: "Storage & Cache",
                            detail: formattedTotalCacheSize
                        )
                    }
                    .buttonStyle(SettingsRowButtonStyle())

                    SettingsHairline(leadingInset: 56)

                    NavigationLink(value: SettingsSubpage.licenses) {
                        SettingsNavRow(
                            icon: "doc.text",
                            iconColor: Theme.textPrimary,
                            iconFill: Theme.surfaceDeep,
                            title: "Licenses & Notices",
                            detail: "Apache-2.0"
                        )
                    }
                    .buttonStyle(SettingsRowButtonStyle())

                    ForEach(cloudAccountRegistry.service.legalLinks) { link in
                        SettingsHairline(leadingInset: 56)
                        Link(destination: link.url) {
                            SettingsNavRow(
                                icon: link.iconName,
                                iconColor: link.id == "support" ? Theme.accentForeground : Theme.textSecondary,
                                iconFill: link.id == "support" ? Theme.accent.opacity(0.12) : Theme.surfaceDeep,
                                title: LocalizedStringKey(link.title),
                                detail: ""
                            )
                        }
                        .buttonStyle(SettingsRowButtonStyle())
                    }
                }
            }
        }
    }

    // MARK: - Log Out

    private var logoutSection: some View {
        SettingsCard {
            Button {
                logoutTarget = store.activeAccount
            } label: {
                Text("Log out")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Theme.danger)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .contentShape(Rectangle())
            }
            .buttonStyle(SettingsRowButtonStyle())
            .disabled(store.activeAccount == nil)
        }
        .padding(.top, 4)
    }

    private var versionFooter: some View {
        let shortVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let edition = MobileCloudExtensionBootstrap.buildEdition.rawValue
        return Group {
            if !shortVersion.isEmpty {
                Text(verbatim: "Adeck \(shortVersion) · \(edition)")
                    .font(.system(size: 12, weight: .regular).monospacedDigit())
                    .foregroundStyle(Theme.textTertiary.opacity(0.75))
                    .frame(maxWidth: .infinity)
                    .padding(.top, -6)
            }
        }
    }

    // MARK: - Helpers

    private func refreshCacheStats() async {
        async let imgBytes = MobileImagePipeline.shared.diskCacheUsageBytes()
        async let sessStats = store.sessionCacheStats()
        imageCacheBytes = await imgBytes
        sessionCacheStats = await sessStats
    }

    private var usernameDisplay: String {
        let raw = store.activeAccount?.login.user.username ?? ""
        return raw.isEmpty ? (store.activeAccount?.displayName ?? "") : raw
    }

    private var serverDisplay: String {
        store.activeAccount?.serverHostDisplay
            ?? store.server.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
    }

    private var terminalSummary: String {
        let pct = "\(Int(round(store.terminalFontScale * 100)))%"
        let mode = store.terminalInputMode == .live
            ? String(localized: "Live")
            : String(localized: "Command Bar")
        return "\(pct) · \(mode)"
    }

    private var formattedTotalCacheSize: String {
        ByteCountFormatter.string(
            fromByteCount: imageCacheBytes + sessionCacheStats.totalBytes,
            countStyle: .file
        )
    }

    private var logoutAlertTitle: String {
        guard let target = logoutTarget else { return String(localized: "Log out?") }
        if store.accounts.count <= 1 {
            return String(localized: "Log out?")
        }
        return String(localized: "Log out @\(target.login.user.username)?")
    }

    private var logoutAlertMessage: String {
        guard let target = logoutTarget else {
            return String(localized: "This phone will disconnect. Terminal tasks on your remote host will keep running.")
        }
        if store.accounts.count <= 1 {
            return String(localized: "This phone will disconnect. Terminal tasks on your remote host will keep running.")
        }
        if target.id == store.activeAccountID {
            return String(localized: "This account will be removed from this phone and you will switch to another signed-in account. Terminal tasks on your remote host will keep running.")
        }
        return String(localized: "Only this account will be removed from this phone. Your active account will stay connected.")
    }
}

// MARK: - Shared Refined Settings Primitives

struct SettingsSectionHeader: View {
    let title: LocalizedStringKey

    var body: some View {
        Text(title)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 14)
    }
}

struct SettingsSectionFooter: View {
    let text: LocalizedStringKey

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
    }
}

struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .background(Theme.groupedCard)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.groupedCardBorder, lineWidth: 0.75)
            )
    }
}

struct SettingsHairline: View {
    var leadingInset: CGFloat = 16

    var body: some View {
        Rectangle()
            .fill(Theme.groupedSeparator)
            .frame(height: 0.5)
            .padding(.leading, leadingInset)
    }
}

struct SettingsIconBadge: View {
    let systemName: String
    var color: Color = Theme.textPrimary
    var fill: Color = Theme.surfaceDeep

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(color)
            .frame(width: 28, height: 28)
            .background(fill)
            .clipShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
    }
}

struct SettingsNavRow: View {
    let icon: String
    var iconColor: Color = Theme.textPrimary
    var iconFill: Color = Theme.surfaceDeep
    let title: LocalizedStringKey
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            SettingsIconBadge(systemName: icon, color: iconColor, fill: iconFill)

            Text(title)
                .font(.system(size: 15.5, weight: .regular))
                .foregroundStyle(Theme.textPrimary)

            Spacer(minLength: 8)

            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }

            Image(systemName: "chevron.right")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.textTertiary.opacity(0.75))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12.5)
        .contentShape(Rectangle())
    }
}

struct SettingsRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed
                    ? Theme.textPrimary.opacity(0.045)
                    : Color.clear
            )
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

/// Clean custom segmented control avoiding nested heavy borders and stock gray troughs.
struct SettingsSegmentedControl<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> LocalizedStringKey
    var icon: ((Option) -> String)? = nil

    @Namespace private var thumbNamespace
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 3) {
            ForEach(options, id: \.self) { option in
                let isSelected = selection == option
                Button {
                    guard selection != option else { return }
                    MobileHaptics.selection()
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                        selection = option
                    }
                } label: {
                    HStack(spacing: 5) {
                        if let icon {
                            Image(systemName: icon(option))
                                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        }
                        Text(title(option))
                            .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundStyle(isSelected ? Theme.textPrimary : Theme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(colorScheme == .dark ? Theme.surfaceRaised : Color.white)
                                .shadow(
                                    color: Color.black.opacity(colorScheme == .dark ? 0.28 : 0.07),
                                    radius: 3,
                                    x: 0,
                                    y: 1
                                )
                                .matchedGeometryEffect(id: "settings-segment-thumb", in: thumbNamespace)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Theme.surfaceDeep)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// Dedicated subview so SwiftUI directly observes `MobileDeviceChannelManager`
/// transitions (connecting -> P2P / encrypted relay) when toggling transport mode.
private struct SettingsConnectionSection: View {
    @ObservedObject var store: MobileStore
    @ObservedObject var deviceChannel: MobileDeviceChannelManager

    private var connectionStatusColor: Color {
        switch deviceChannel.state {
        case .connected: Theme.success
        case .connecting: Theme.warning
        case .disconnected: Theme.textTertiary
        }
    }

    private var connectionStatusSummary: String {
        switch deviceChannel.state {
        case .connected:
            switch deviceChannel.transport {
            case .p2p: return String(localized: "Connected · Direct P2P (E2EE)")
            case .wsRelay: return String(localized: "Connected · Encrypted Relay (E2EE)")
            case .none: return String(localized: "Connected")
            }
        case .connecting:
            return deviceChannel.stage.localizedDescription
        case .disconnected:
            return String(localized: "Disconnected")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center) {
                SettingsSectionHeader(title: "Connection")
                Spacer()
                MobileE2EEBadge(
                    mode: deviceChannel.transport != .none
                        ? MobileE2EEConnectionMode(deviceTransport: deviceChannel.transport)
                        : (store.mode == "relay" ? .relay : .ready),
                    fingerprint: deviceChannel.hostKeyFingerprint
                        ?? store.devices.first(where: { $0.id == store.selectedDeviceID })?.e2ee_key_fingerprint,
                    style: .settings
                )
                .padding(.trailing, 4)
            }

            SettingsCard {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 10) {
                        SettingsSegmentedControl(
                            options: ["auto", "relay"],
                            selection: $store.mode,
                            title: { $0 == "auto" ? LocalizedStringKey("Automatic") : LocalizedStringKey("Server relay") }
                        )

                        Text(
                            store.mode == "auto"
                                ? "Try P2P first, then use Server relay if unavailable."
                                : "Connect through Server without attempting P2P."
                        )
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 4)
                    }
                    .padding(12)

                    if store.selectedDeviceID != nil {
                        SettingsHairline(leadingInset: 16)
                        HStack(spacing: 9) {
                            Circle()
                                .fill(connectionStatusColor)
                                .frame(width: 7, height: 7)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(connectionStatusSummary)
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(Theme.textPrimary)
                                if deviceChannel.isP2PCircuitOpen && store.mode == "auto" {
                                    Text("Using encrypted relay on this network for stability.")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(Theme.textTertiary)
                                }
                            }

                            Spacer(minLength: 8)

                            Button {
                                deviceChannel.forceReconnect()
                                MobileHaptics.light()
                            } label: {
                                Text("Reconnect")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Theme.accentForeground)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Theme.accent.opacity(0.11))
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                }
            }
        }
    }
}
