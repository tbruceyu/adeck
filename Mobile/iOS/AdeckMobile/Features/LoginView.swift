import AdeckMobileCloudBridge
import SwiftUI

struct LoginView: View {
    enum Mode {
        case initial
        case addAccount
    }

    @ObservedObject var store: MobileStore
    @ObservedObject private var cloudAccountRegistry = MobileCloudAccountRegistry.shared
    var networkPermission: MobileNetworkPermissionMonitor? = nil
    var mode: Mode = .initial
    var onSignedIn: (() -> Void)? = nil

    private var isAddingAccount: Bool {
        mode == .addAccount
    }

    private var versionText: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        return "Adeck Mobile · v\(short) · \(MobileCloudExtensionBootstrap.buildEdition.rawValue)"
    }

    var body: some View {
        let context = MobileCloudLoginContext(
            isAddingAccount: isAddingAccount,
            deviceName: MobileDeviceIdentity.displayName,
            hostError: store.error,
            versionText: versionText,
            clearHostError: { [weak store] in
                store?.error = nil
            },
            makeLogoView: {
                AnyView(
                    Image("AppLogo")
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 100, height: 100)
                        .shadow(color: .black.opacity(0.26), radius: 14, y: 6)
                )
            },
            makeNetworkBannerView: { server in
                guard let networkPermission else { return nil }
                return AnyView(
                    LoginNetworkPermissionBanner(
                        monitor: networkPermission,
                        server: server
                    )
                )
            },
            makeStandaloneLoginView: {
                AnyView(
                    StandaloneLoginView(
                        store: store,
                        networkPermission: networkPermission,
                        isAddingAccount: isAddingAccount,
                        isRootScreen: false,
                        onSignedIn: onSignedIn
                    )
                )
            },
            completeSignIn: { [weak store] session in
                guard let store else { return }
                try await store.activateExternalAccount(session)
            },
            onSignedIn: onSignedIn,
            triggerHaptic: { kind in
                switch kind {
                case .success:
                    MobileHaptics.success()
                case .error:
                    MobileHaptics.error()
                }
            }
        )

        if let cloudRoot = cloudAccountRegistry.service.makeCloudLoginRootView(context: context) {
            cloudRoot
        } else {
            let standalone = StandaloneLoginView(
                store: store,
                networkPermission: networkPermission,
                isAddingAccount: isAddingAccount,
                isRootScreen: !isAddingAccount,
                onSignedIn: onSignedIn
            )
            if isAddingAccount {
                standalone
            } else {
                NavigationStack {
                    standalone
                        .toolbar(.hidden, for: .navigationBar)
                }
            }
        }
    }
}

// MARK: - Dedicated Standalone Server Login Page

private struct StandaloneLoginView: View {
    private enum FocusField: Hashable {
        case server
        case username
        case password
        case confirmPassword
    }

    @ObservedObject var store: MobileStore
    var networkPermission: MobileNetworkPermissionMonitor?
    let isAddingAccount: Bool
    var isRootScreen: Bool = false
    var onSignedIn: (() -> Void)?

    @State private var standaloneServer = ""
    @State private var standaloneUsername = ""
    @State private var standalonePassword = ""
    @State private var standaloneConfirmPassword = ""
    @State private var isCreatingAccount = false
    @State private var registrationEnabled = true
    @State private var submitting = false
    @State private var errorMessage: String?
    @State private var noticeMessage: String?
    @FocusState private var focusedField: FocusField?

    private var canSubmit: Bool {
        !submitting
            && !standaloneServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !standaloneUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !standalonePassword.isEmpty
            && (!isCreatingAccount || !standaloneConfirmPassword.isEmpty)
    }

    private var versionText: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        return "Adeck Mobile · v\(short) · \(MobileCloudExtensionBootstrap.buildEdition.rawValue)"
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    if isRootScreen {
                        VStack(spacing: 10) {
                            Image("AppLogo")
                                .resizable()
                                .interpolation(.high)
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 76, height: 76)
                                .shadow(color: .black.opacity(0.22), radius: 12, y: 5)
                            Text("Adeck")
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(Theme.textPrimary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 20)
                        .padding(.bottom, 4)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Standalone Server")
                            .font(.system(size: isRootScreen ? 22 : 26, weight: .bold))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Connect to your self-hosted adeck-gateway (--standalone) server.")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let networkPermission, !standaloneServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        LoginNetworkPermissionBanner(
                            monitor: networkPermission,
                            server: standaloneServer
                        )
                    }

                    if let errorMessage {
                        ErrorBannerView(message: errorMessage, onDismiss: { self.errorMessage = nil })
                    }

                    if let noticeMessage {
                        Text(noticeMessage)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Theme.success)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Theme.success.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                    }

                    VStack(spacing: 12) {
                        styledField(isFocused: focusedField == .server) {
                            TextField(
                                String(localized: "Server URL"),
                                text: $standaloneServer,
                                prompt: Text(verbatim: "https://relay.example.com")
                            )
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.next)
                            .focused($focusedField, equals: .server)
                            .onSubmit { focusedField = .username }
                            .disabled(submitting)
                            .accessibilityIdentifier("standalone-server-field")
                        }

                        styledField(isFocused: focusedField == .username) {
                            TextField(String(localized: "Username"), text: $standaloneUsername)
                                .textContentType(.username)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.next)
                                .focused($focusedField, equals: .username)
                                .onSubmit { focusedField = .password }
                                .disabled(submitting)
                                .accessibilityIdentifier("standalone-username-field")
                        }

                        styledField(isFocused: focusedField == .password) {
                            SecureField(String(localized: "Password"), text: $standalonePassword)
                                .textContentType(isCreatingAccount ? .newPassword : .password)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(isCreatingAccount ? .next : .go)
                                .focused($focusedField, equals: .password)
                                .onSubmit {
                                    if isCreatingAccount {
                                        focusedField = .confirmPassword
                                    } else {
                                        triggerStandaloneSubmit()
                                    }
                                }
                                .disabled(submitting)
                                .accessibilityIdentifier("standalone-password-field")
                        }

                        if isCreatingAccount {
                            styledField(isFocused: focusedField == .confirmPassword) {
                                SecureField(String(localized: "Confirm Password"), text: $standaloneConfirmPassword)
                                    .textContentType(.newPassword)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .submitLabel(.go)
                                    .focused($focusedField, equals: .confirmPassword)
                                    .onSubmit { triggerStandaloneSubmit() }
                                    .disabled(submitting)
                            }
                        }

                        Button {
                            triggerStandaloneSubmit()
                        } label: {
                            HStack(spacing: 8) {
                                if submitting {
                                    ProgressView().tint(Theme.primaryActionForeground)
                                }
                                Text(isCreatingAccount ? String(localized: "Create Account") : String(localized: "Log In"))
                            }
                        }
                        .buttonStyle(PrimaryButtonStyle(busy: submitting))
                        .disabled(!canSubmit)
                        .padding(.top, 4)
                        .accessibilityIdentifier("standalone-submit-button")

                        if isCreatingAccount {
                            Button(String(localized: "Back to Log In")) {
                                isCreatingAccount = false
                                errorMessage = nil
                            }
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.accentForeground)
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                            .disabled(submitting)
                        } else if registrationEnabled {
                            Button(String(localized: "Create Account")) {
                                isCreatingAccount = true
                                errorMessage = nil
                                noticeMessage = nil
                            }
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.accentForeground)
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                            .disabled(submitting)
                        }
                    }

                    if isRootScreen {
                        Text(versionText)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textTertiary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 12)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 24)
                .padding(.bottom, 32)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if standaloneServer.isEmpty {
                let currentNormalized = RemoteServerDefaults.normalized(store.server)
                let cloudNormalized = MobileCloudAccountRegistry.shared.service.defaultCloudServerURL
                    .map(RemoteServerDefaults.normalized)
                if currentNormalized != cloudNormalized && !currentNormalized.isEmpty {
                    standaloneServer = store.server
                }
            }
            focusedField = standaloneServer.isEmpty ? .server : .username
        }
        .task(id: standaloneServer) {
            let trimmed = standaloneServer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                registrationEnabled = true
                return
            }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let caps = await store.fetchServerCapabilities(server: trimmed)
            registrationEnabled = caps.registrationEnabled
        }
    }

    private func styledField<Content: View>(
        isFocused: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.horizontal, 14)
            .frame(height: 50)
            .background(Theme.surface)
            .overlay(
                RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                    .stroke(
                        isFocused ? Theme.accent : Theme.border,
                        lineWidth: isFocused ? 1.5 : 1
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
    }

    private func triggerStandaloneSubmit() {
        guard !submitting else { return }
        errorMessage = nil
        noticeMessage = nil
        let targetServer = standaloneServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = standaloneUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetServer.isEmpty, !trimmedUser.isEmpty, !standalonePassword.isEmpty else { return }

        if isCreatingAccount && standalonePassword != standaloneConfirmPassword {
            errorMessage = String(localized: "Passwords do not match.")
            MobileHaptics.error()
            return
        }

        submitting = true
        Task {
            defer { submitting = false }
            if isCreatingAccount {
                if let err = await store.register(
                    username: trimmedUser,
                    password: standalonePassword,
                    server: targetServer,
                    reportErrorToStore: !isAddingAccount
                ) {
                    errorMessage = err
                    MobileHaptics.error()
                } else {
                    isCreatingAccount = false
                    standaloneConfirmPassword = ""
                    noticeMessage = String(localized: "Account created. Please log in.")
                    MobileHaptics.success()
                }
            } else {
                if let err = await store.signIn(
                    username: trimmedUser,
                    password: standalonePassword,
                    server: targetServer,
                    reportErrorToStore: !isAddingAccount
                ) {
                    errorMessage = err
                    MobileHaptics.error()
                } else {
                    errorMessage = nil
                    standalonePassword = ""
                    standaloneConfirmPassword = ""
                    MobileHaptics.success()
                    onSignedIn?()
                }
            }
        }
    }
}

private struct LoginNetworkPermissionBanner: View {
    @ObservedObject var monitor: MobileNetworkPermissionMonitor
    let server: String

    var body: some View {
        if monitor.status == .restricted {
            NetworkPermissionBannerView(
                isProbing: monitor.isProbing,
                onOpenSettings: { monitor.openSystemSettings() },
                onRetry: { monitor.retry(server: server) }
            )
        }
    }
}
