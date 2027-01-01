import AdeckMobileCloudBridge
import SwiftUI

struct AccountSettingsView: View {
    @ObservedObject var store: MobileStore
    @ObservedObject private var cloudAccountRegistry = MobileCloudAccountRegistry.shared
    @State private var showingAddAccount = false
    @State private var showingCredentialsSheet = false
    @State private var showingExtensionUsernameSheet = false
    @State private var sessionPendingRevoke: RemoteLoginSession?
    @State private var revokingSessionID: String?
    @State private var logoutTarget: StoredAccount?
    @State private var loggingOut = false
    @State private var showingDeleteAccountAlert = false
    @State private var deletingAccount = false
    @State private var deleteAccountError: String?

    private var otherAccounts: [StoredAccount] {
        store.accounts.filter { $0.id != store.activeAccountID }
    }

    private var activeServer: String {
        store.activeAccount?.server ?? store.server
    }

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
                if let detailsError = deleteAccountError ?? store.accountDetailsError, !detailsError.isEmpty {
                    ErrorBannerView(message: detailsError, onDismiss: {
                        deleteAccountError = nil
                        Task { await store.refreshAccountDetails() }
                    })
                }

                profileSection
                signInSecuritySection
                activeSessionsSection
                accountsSection
                deleteAccountSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 32)
        }
        .background(Theme.groupedBg.ignoresSafeArea())
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .task(id: store.activeAccountID) {
            if store.activeAccountID != nil {
                await store.refreshAccountDetails()
            }
        }
        .sheet(isPresented: $showingAddAccount) {
            AddAccountSheet(store: store)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingCredentialsSheet) {
            AccountCredentialsSheet(store: store)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingExtensionUsernameSheet) {
            if let callbacks = cloudAccountCallbacks,
               let usernameSheet = cloudAccountRegistry.service.makeAccountUsernameEditSheet(callbacks: callbacks) {
                usernameSheet
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
            }
        }
        .alert(
            String(localized: "Delete Account Permanently?"),
            isPresented: $showingDeleteAccountAlert
        ) {
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Delete Account"), role: .destructive) {
                guard !deletingAccount, let accountID = store.activeAccountID else { return }
                deletingAccount = true
                deleteAccountError = nil
                Task {
                    let err = await store.deleteAccount(accountID: accountID)
                    deletingAccount = false
                    if let err, !err.isEmpty {
                        deleteAccountError = err
                        MobileHaptics.error()
                    } else {
                        MobileHaptics.success()
                    }
                }
            }
        } message: {
            Text(
                cloudAccountRegistry.service.deleteAccountWarningMessage(forServer: activeServer)
                    ?? String(localized: "This permanently deletes your account, signs out all devices, and removes your registered hosts. This action cannot be undone.")
            )
        }
        .alert(
            String(localized: "Revoke this login session?"),
            isPresented: Binding(
                get: { sessionPendingRevoke != nil },
                set: { if !$0 { sessionPendingRevoke = nil } }
            )
        ) {
            Button(String(localized: "Cancel"), role: .cancel) {
                sessionPendingRevoke = nil
            }
            if let target = sessionPendingRevoke {
                Button(String(localized: "Revoke"), role: .destructive) {
                    sessionPendingRevoke = nil
                    revokingSessionID = target.id
                    Task {
                        let ok = await store.revokeLoginSession(id: target.id)
                        revokingSessionID = nil
                        if ok { MobileHaptics.success() } else { MobileHaptics.error() }
                    }
                }
            }
        } message: {
            Text("That device will be signed out immediately and will need to sign in again.")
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
            Text("Only this account will be removed from this phone. Your active account will stay connected.")
        }
    }

    // MARK: - Profile Card

    private var profileSection: some View {
        SettingsCard {
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    if let account = store.activeAccount {
                        AccountAvatarBadge(account: account, size: 54)
                    } else {
                        Circle()
                            .fill(Theme.surfaceRaised)
                            .frame(width: 54, height: 54)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(usernameDisplay)
                                .font(.system(size: 18, weight: .semibold))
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
                }
                .padding(16)

                SettingsHairline(leadingInset: 16)

                Button {
                    if let callbacks = cloudAccountCallbacks,
                       cloudAccountRegistry.service.makeAccountUsernameEditSheet(callbacks: callbacks) != nil {
                        showingExtensionUsernameSheet = true
                    } else {
                        showingCredentialsSheet = true
                    }
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(
                            systemName: "at",
                            color: Theme.textSecondary,
                            fill: Theme.surfaceDeep
                        )
                        Text("Username")
                            .font(.system(size: 15.5))
                            .foregroundStyle(Theme.textPrimary)
                        Spacer(minLength: 8)
                        Text(usernameDisplay)
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                        Text("Edit")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.accentForeground)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12.5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SettingsRowButtonStyle())

                if let consoleRow = cloudAccountRegistry.service.makeAccountConsoleLinkRow(forServer: activeServer) {
                    consoleRow
                }
            }
        }
    }

    // MARK: - Sign-In & Security

    @ViewBuilder
    private var signInSecuritySection: some View {
        if let callbacks = cloudAccountCallbacks,
           let cloudSecuritySection = cloudAccountRegistry.service.makeAccountSecuritySection(callbacks: callbacks) {
            cloudSecuritySection
        } else {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    SettingsSectionHeader(title: "Sign-In & Security")
                    Spacer()
                    if store.isLoadingAccountDetails {
                        ProgressView()
                            .scaleEffect(0.72)
                            .padding(.trailing, 14)
                    }
                }

                SettingsCard {
                    Button {
                        showingCredentialsSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(
                                systemName: "key.fill",
                                color: Theme.textSecondary,
                                fill: Theme.surfaceDeep
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Username & Password")
                                    .font(.system(size: 15.5))
                                    .foregroundStyle(Theme.textPrimary)
                                Text(store.hasPassword ? String(localized: "Enabled") : String(localized: "Not Set"))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(store.hasPassword ? Theme.success : Theme.textSecondary)
                            }
                            Spacer(minLength: 8)
                            Text(store.hasPassword ? String(localized: "Edit") : String(localized: "Set Up"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.accentForeground)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SettingsRowButtonStyle())
                }
            }
        }
    }

    // MARK: - Active Login Sessions

    private var activeSessionsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                SettingsSectionHeader(title: "Active Login Sessions")
                Spacer()
                Button {
                    Task { await store.refreshAccountDetails() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 14)
                }
                .buttonStyle(.plain)
                .disabled(store.isLoadingAccountDetails)
            }

            SettingsCard {
                if store.activeLoginSessions.isEmpty {
                    Text(
                        store.isLoadingAccountDetails
                            ? String(localized: "Loading…")
                            : String(localized: "No active sessions found.")
                    )
                    .font(.system(size: 13.5))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(store.activeLoginSessions.enumerated()), id: \.element.id) { idx, session in
                            HStack(spacing: 12) {
                                SettingsIconBadge(
                                    systemName: platformIcon(for: session.platform),
                                    color: session.is_current ? Theme.accentForeground : Theme.textSecondary,
                                    fill: session.is_current ? Theme.accent.opacity(0.12) : Theme.surfaceDeep
                                )

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(session.device_name)
                                            .font(.system(size: 14.5, weight: .medium))
                                            .foregroundStyle(Theme.textPrimary)
                                            .lineLimit(1)
                                        if session.is_current {
                                            Text("This Device")
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundStyle(Theme.accentForeground)
                                                .padding(.horizontal, 6.5)
                                                .padding(.vertical, 2)
                                                .background(Theme.accent.opacity(0.12))
                                                .clipShape(Capsule())
                                        }
                                    }
                                    Text("\(platformLabel(for: session.platform)) · \(formattedRelativeTime(session.last_seen))")
                                        .font(.system(size: 12))
                                        .foregroundStyle(Theme.textSecondary)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 8)

                                if !session.is_current {
                                    if revokingSessionID == session.id {
                                        ProgressView().scaleEffect(0.75)
                                    } else {
                                        Button(String(localized: "Revoke")) {
                                            sessionPendingRevoke = session
                                        }
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(Theme.danger)
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11.5)

                            if idx < store.activeLoginSessions.count - 1 {
                                SettingsHairline(leadingInset: 56)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Other Accounts & Add Account (No Active Account Duplication)

    private var accountsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            SettingsSectionHeader(title: otherAccounts.isEmpty ? "Accounts" : "Other Accounts")

            SettingsCard {
                VStack(spacing: 0) {
                    ForEach(Array(otherAccounts.enumerated()), id: \.element.id) { index, account in
                        AccountRowView(
                            account: account,
                            isActive: false,
                            onSelect: {
                                MobileHaptics.selection()
                                store.switchAccount(to: account.id)
                            },
                            onSignOut: {
                                logoutTarget = account
                            }
                        )
                        .padding(.horizontal, 16)

                        if index < otherAccounts.count - 1 {
                            SettingsHairline(leadingInset: 66)
                        }
                    }

                    if !otherAccounts.isEmpty {
                        SettingsHairline(leadingInset: 16)
                    }

                    Button {
                        showingAddAccount = true
                    } label: {
                        HStack(spacing: 12) {
                            SettingsIconBadge(
                                systemName: "person.badge.plus",
                                color: Theme.accentForeground,
                                fill: Theme.accent.opacity(0.12)
                            )
                            Text("Add account")
                                .font(.system(size: 15.5, weight: .medium))
                                .foregroundStyle(Theme.accentForeground)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Theme.textTertiary.opacity(0.75))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12.5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SettingsRowButtonStyle())
                }
            }

            SettingsSectionFooter(
                text: "Each account keeps its own server, remote hosts, saved sessions, drafts, and settings completely isolated."
            )
        }
    }

    // MARK: - Delete Account

    private var deleteAccountSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            SettingsSectionHeader(title: "Danger Zone")

            SettingsCard {
                Button {
                    showingDeleteAccountAlert = true
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(
                            systemName: "trash.fill",
                            color: Theme.danger,
                            fill: Theme.danger.opacity(0.12)
                        )
                        Text("Delete Account")
                            .font(.system(size: 15.5, weight: .medium))
                            .foregroundStyle(Theme.danger)
                        Spacer()
                        if deletingAccount {
                            ProgressView().scaleEffect(0.8)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12.5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SettingsRowButtonStyle())
                .disabled(deletingAccount || store.activeAccount == nil)
                .accessibilityIdentifier("settings-delete-account-button")
            }

            SettingsSectionFooter(
                text: "Permanently deletes your account and removes all personal data, linked sign-in methods, and synced records."
            )
        }
    }

    // MARK: - Helpers

    private var usernameDisplay: String {
        let raw = store.activeAccount?.login.user.username ?? ""
        return raw.isEmpty ? (store.activeAccount?.displayName ?? "") : raw
    }

    private var serverDisplay: String {
        store.activeAccount?.serverHostDisplay
            ?? store.server.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
    }

    private var logoutAlertTitle: String {
        guard let target = logoutTarget else { return String(localized: "Log out?") }
        return String(localized: "Log out @\(target.login.user.username)?")
    }

    private func platformIcon(for platform: String) -> String {
        switch platform.lowercased() {
        case "macos": return "desktopcomputer"
        case "ios": return "iphone"
        case "web": return "globe"
        case "linux", "cli", "daemon": return "terminal"
        default: return "laptopcomputer"
        }
    }

    private func platformLabel(for platform: String) -> String {
        switch platform.lowercased() {
        case "macos": return "macOS"
        case "ios": return "iOS"
        case "web": return "Web"
        case "cli": return "CLI"
        case "linux": return "Linux"
        case "daemon": return "Daemon"
        default: return platform
        }
    }

    private func formattedRelativeTime(_ isoString: String) -> String {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        guard let date = fractional.date(from: isoString) ?? standard.date(from: isoString) else {
            return isoString
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - Standalone Credentials Sheet

struct AccountCredentialsSheet: View {
    private enum UsernameCheckState: Equatable {
        case idle
        case checking
        case available(isCurrent: Bool)
        case taken
        case invalid
    }

    @ObservedObject var store: MobileStore
    @Environment(\.dismiss) private var dismiss

    @State private var usernameDraft = ""
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var checkState: UsernameCheckState = .idle
    @State private var checkTask: Task<Void, Never>?
    @State private var submitting = false
    @State private var errorMessage: String?

    private var hasExistingPassword: Bool { store.hasPassword }

    private var currentUsername: String {
        store.activeAccount?.login.user.username ?? ""
    }

    private var normalizedUsername: String {
        usernameDraft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var normalizedCurrentUsername: String {
        currentUsername.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var usernameChanged: Bool {
        normalizedUsername != normalizedCurrentUsername
    }

    private var isUsernameFormatValid: Bool {
        Self.isValidUsernameFormat(normalizedUsername)
    }

    private var wantsPasswordUpdate: Bool {
        !hasExistingPassword || !newPassword.isEmpty
    }

    private var isPasswordValid: Bool {
        !wantsPasswordUpdate || (newPassword.count >= 8 && newPassword.count <= 256)
    }

    private var isConfirmValid: Bool {
        !wantsPasswordUpdate || newPassword == confirmPassword
    }

    private var isCurrentPasswordValid: Bool {
        !hasExistingPassword || !wantsPasswordUpdate || !currentPassword.isEmpty
    }

    private var hasAnyChange: Bool {
        !hasExistingPassword || usernameChanged || !newPassword.isEmpty
    }

    private var canSave: Bool {
        guard !submitting, hasAnyChange, isUsernameFormatValid, isPasswordValid, isConfirmValid, isCurrentPasswordValid else {
            return false
        }
        switch checkState {
        case .checking, .taken, .invalid:
            return false
        case .idle, .available:
            return true
        }
    }

    private static func isValidUsernameFormat(_ value: String) -> Bool {
        guard value.count >= 3, value.count <= 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 95 || v == 46 || v == 45
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.groupedBg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(hasExistingPassword
                             ? String(localized: "Your username is unique on this server. Leave the new password blank to keep your current password.")
                             : String(localized: "Choose a unique username and password for this server."))
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.textSecondary)

                        if let errorMessage, !errorMessage.isEmpty {
                            ErrorBannerView(message: errorMessage, onDismiss: { self.errorMessage = nil })
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Username")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.textSecondary)
                            HStack(spacing: 6) {
                                Text("@")
                                    .font(.system(size: 15, design: .monospaced))
                                    .foregroundStyle(Theme.textSecondary)
                                TextField("username", text: $usernameDraft)
                                    .font(.system(size: 15, design: .monospaced))
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled(true)
                                    .disabled(submitting)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 11)
                            .background(Theme.groupedCard)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Theme.groupedCardBorder, lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            availabilityView
                        }

                        if hasExistingPassword {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Current Password")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Theme.textSecondary)
                                SecureField("••••••••", text: $currentPassword)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 11)
                                    .background(Theme.groupedCard)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .stroke(Theme.groupedCardBorder, lineWidth: 1)
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .disabled(submitting)
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text(hasExistingPassword
                                 ? String(localized: "New Password (optional)")
                                 : String(localized: "Password"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.textSecondary)
                            SecureField("••••••••", text: $newPassword)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 11)
                                .background(Theme.groupedCard)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(Theme.groupedCardBorder, lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .disabled(submitting)
                            Text("At least 8 characters.")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.textTertiary)
                        }

                        if wantsPasswordUpdate {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Confirm Password")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Theme.textSecondary)
                                SecureField("••••••••", text: $confirmPassword)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 11)
                                    .background(Theme.groupedCard)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .stroke(Theme.groupedCardBorder, lineWidth: 1)
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .disabled(submitting)
                                if !confirmPassword.isEmpty && !isConfirmValid {
                                    Text("Passwords do not match.")
                                        .font(.system(size: 12))
                                        .foregroundStyle(Theme.danger)
                                }
                            }
                        }

                        Button {
                            save()
                        } label: {
                            HStack {
                                if submitting {
                                    ProgressView()
                                        .tint(.white)
                                } else {
                                    Text("Save")
                                        .font(.system(size: 16, weight: .semibold))
                                }
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(canSave ? Theme.accentSolidFill : Theme.accentSolidFill.opacity(0.4))
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSave)
                        .padding(.top, 6)
                    }
                    .padding(20)
                }
            }
            .navigationTitle(hasExistingPassword
                             ? String(localized: "Username & Password")
                             : String(localized: "Set Username & Password"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(submitting)
                }
            }
        }
        .onAppear {
            usernameDraft = currentUsername
            checkState = isUsernameFormatValid ? .available(isCurrent: true) : .invalid
        }
        .onDisappear {
            checkTask?.cancel()
        }
        .onChange(of: usernameDraft) { _, _ in
            errorMessage = nil
            scheduleUsernameCheck()
        }
        .onChange(of: currentPassword) { _, _ in errorMessage = nil }
        .onChange(of: newPassword) { _, _ in errorMessage = nil }
        .onChange(of: confirmPassword) { _, _ in errorMessage = nil }
    }

    @ViewBuilder
    private var availabilityView: some View {
        switch checkState {
        case .checking:
            HStack(spacing: 6) {
                ProgressView().scaleEffect(0.75)
                Text("Checking availability…")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
            }
        case .available(let isCurrent):
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.success)
                Text(isCurrent
                     ? String(localized: "Current username")
                     : String(localized: "Username is available"))
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.success)
            }
        case .taken:
            HStack(spacing: 5) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.danger)
                Text("This username is already taken")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.danger)
            }
        case .invalid:
            Text("3–64 lowercase letters, numbers, dots, dashes, or underscores.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.warning)
        case .idle:
            Text("3–64 lowercase letters, numbers, dots, dashes, or underscores.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textTertiary)
        }
    }

    private func scheduleUsernameCheck() {
        checkTask?.cancel()
        let candidate = normalizedUsername
        guard Self.isValidUsernameFormat(candidate) else {
            checkState = .invalid
            return
        }
        if candidate == normalizedCurrentUsername {
            checkState = .available(isCurrent: true)
            return
        }
        checkState = .checking
        checkTask = Task {
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            let result = await store.checkUsernameAvailability(candidate)
            guard !Task.isCancelled else { return }
            guard normalizedUsername == candidate else { return }
            guard let result else {
                checkState = .idle
                return
            }
            if !result.valid {
                checkState = .invalid
            } else if result.available {
                checkState = .available(isCurrent: result.is_current)
            } else {
                checkState = .taken
            }
        }
    }

    private func save() {
        guard canSave else { return }
        submitting = true
        errorMessage = nil
        let targetUsername = normalizedUsername
        let curPW = hasExistingPassword && wantsPasswordUpdate ? currentPassword : nil
        let nextPW = wantsPasswordUpdate ? newPassword : nil
        Task {
            let err = await store.updateAccountCredentials(
                username: targetUsername,
                currentPassword: curPW,
                newPassword: nextPW
            )
            submitting = false
            if let err, !err.isEmpty {
                MobileHaptics.error()
                errorMessage = err
            } else {
                MobileHaptics.success()
                dismiss()
            }
        }
    }
}
