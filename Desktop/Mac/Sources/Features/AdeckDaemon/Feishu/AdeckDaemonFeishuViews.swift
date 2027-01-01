#if os(macOS)
import AppKit
import AdeckHUD
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Rich Feishu / Lark bot setup & status panel embedded inside Settings → AdeckDaemon → Channels,
/// backed by `lark-cli` for QR bot creation / Keychain credentials / bot identity and by the
/// headless Rust `adeck-daemon` daemon for the live long connection.
struct AdeckDaemonFeishuChannelContent: View {
    @ObservedObject private var feishu: AdeckDaemonFeishuSetupController
    @ObservedObject private var store = AdeckDaemonStore.shared

    init(controller: AdeckDaemonFeishuSetupController = .shared) {
        self._feishu = ObservedObject(wrappedValue: controller)
    }

    @State private var appID = ""
    @State private var appSecret = ""
    @State private var initializing = false
    @State private var syncingPermissions = false
    @State private var showManualSetup = false
    @State private var copiedLink = false
    @State private var copiedInstallCommand = false

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { feishu.isDaemonChannelEnabled },
            set: { newValue in
                Task { await feishu.setChannelEnabled(newValue) }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Toggle(String(localized: "Enable Feishu Bot"), isOn: enabledBinding)
                    .disabled(feishu.isApplyingDaemonChange || feishu.qrSetupState.isInProgress)
                if feishu.isApplyingDaemonChange {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if let botName = feishu.displayBotName, !botName.isEmpty {
                LabeledContent(String(localized: "Bot Name")) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(verbatim: botName)
                            .font(.body.weight(.medium))
                            .textSelection(.enabled)
                        if let resolvedAppID = feishu.resolvedAppID {
                            Text(verbatim: resolvedAppID)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            if let channel = feishu.daemonChannel, channel.status.hasPrefix("error:") {
                let errorDetail = channel.status.replacingOccurrences(of: "error:", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                Text(errorDetail)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let path = feishu.cliPath {
                LabeledContent("lark-cli") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(verbatim: path)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        if let version = feishu.cliVersion, !version.isEmpty {
                            Text(verbatim: version)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .textSelection(.enabled)
                        }
                    }
                }
                if case .installed = feishu.cliInstallState {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("lark-cli installed successfully. You can now scan the QR code below to create your bot.")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
            } else {
                AdeckDaemonFeishuMissingCLICard(
                    controller: feishu,
                    copiedInstallCommand: $copiedInstallCommand
                )
            }

            Picker("Platform", selection: $feishu.brand) {
                Text("Feishu (China)").tag(AdeckDaemonFeishuBrand.feishu)
                Text("Lark (Global)").tag(AdeckDaemonFeishuBrand.lark)
            }
            .disabled(feishu.qrSetupState.isInProgress)

            HStack(spacing: 8) {
                TextField("Profile Name", text: $feishu.profile)
                    .textFieldStyle(.roundedBorder)
                    .disabled(feishu.qrSetupState.isInProgress)
                if !feishu.availableProfiles.isEmpty {
                    Menu("Existing") {
                        ForEach(feishu.availableProfiles) { item in
                            Button {
                                feishu.selectProfile(item)
                            } label: {
                                let suffix = item.appID.isEmpty ? "" : " (\(item.appID))"
                                Text(verbatim: "\(item.name)\(suffix)")
                            }
                        }
                    }
                    .fixedSize()
                    .disabled(feishu.qrSetupState.isInProgress)
                }
            }

            HStack(spacing: 10) {
                Button {
                    feishu.startQRBotSetup()
                } label: {
                    Label("Scan QR to Create Bot", systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(.borderedProminent)
                .disabled(feishu.cliPath == nil || feishu.qrSetupState.isInProgress || syncingPermissions)

                Button {
                    syncingPermissions = true
                    Task {
                        await feishu.verifyAndSyncPermissions()
                        syncingPermissions = false
                    }
                } label: {
                    Label("Verify & Sync Permissions", systemImage: "checkmark.shield")
                }
                .disabled(feishu.cliPath == nil || feishu.qrSetupState.isInProgress || syncingPermissions)

                if syncingPermissions {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            AdeckDaemonFeishuQRStatusView(controller: feishu, copiedLink: $copiedLink)

            Text("Creates a Feishu bot via lark-cli, automatically grants required bot permissions and event subscription, saves credentials in macOS Keychain, and registers Bot slash commands.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            DisclosureGroup("Manual App ID / App Secret Setup", isExpanded: $showManualSetup) {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("App ID", text: $appID)
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.username)
                    SecureField("App Secret", text: $appSecret)
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.password)
                    HStack {
                        Button("Initialize Secure Profile") {
                            let secret = appSecret
                            appSecret = ""
                            initializing = true
                            Task {
                                _ = await feishu.initializeProfile(appID: appID, appSecret: secret)
                                initializing = false
                            }
                        }
                        .disabled(
                            initializing
                                || appID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || appSecret.isEmpty
                                || feishu.cliPath == nil
                        )
                        if initializing {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    Text("App Secret is passed to lark-cli via stdin and stored in macOS Keychain.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Enable Bot capability, grant message receive/send permissions, subscribe to im.message.receive_v1 with long connection, then publish the app.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 6)
            }

            Divider()

            Toggle("Allow @Bot in Group Chats", isOn: $feishu.groupMentionEnabled)
                .disabled(feishu.isApplyingDaemonChange)

            if let channel = feishu.daemonChannel {
                HStack(spacing: 8) {
                    Text(verbatim: "\(channel.displayBotName) · \(channel.config?.profile ?? feishu.resolvedProfileName())")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button(String(localized: "Refresh")) {
                        Task { await feishu.refreshProfiles() }
                    }
                    .controlSize(.small)
                    Button(String(localized: "Remove"), role: .destructive) {
                        Task { await feishu.removeDaemonChannel() }
                    }
                    .controlSize(.small)
                    .disabled(feishu.isApplyingDaemonChange)
                }
            }

            if let message = feishu.statusMessage, !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            Task { await feishu.refreshProfiles() }
        }
        .onChange(of: store.daemonChannels) { _, _ in
            // Keep view synchronized whenever the Rust daemon channel list changes.
        }
    }
}

/// Missing `lark-cli` installation guide with one-click npm installation.
struct AdeckDaemonFeishuMissingCLICard: View {
    @ObservedObject var controller: AdeckDaemonFeishuSetupController
    @Binding var copiedInstallCommand: Bool

    var body: some View {
        let installCommand = controller.npmAvailable
            ? AdeckDaemonLarkCLI.npmInstallCommand
            : AdeckDaemonLarkCLI.brewAndNpmInstallCommand

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.orange)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Install lark-cli to Enable Feishu Bot")
                        .font(.subheadline.weight(.semibold))
                    Text("Adeck Daemon uses the official lark-cli to create bots by QR code, configure permissions, and maintain the Feishu long connection.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 8) {
                Text(verbatim: installCommand)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(copiedInstallCommand ? "Copied" : "Copy Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(installCommand, forType: .string)
                    copiedInstallCommand = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        copiedInstallCommand = false
                    }
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))

            if !controller.npmAvailable {
                Text("Node.js 16+ (npm) was not detected on this Mac. Install Node.js first, then run the command above in Terminal.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                if controller.npmAvailable {
                    Button {
                        Task { await controller.installLarkCLI() }
                    } label: {
                        Label("Install lark-cli", systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.cliInstallState.isInstalling)
                }

                Button("Check Again") {
                    controller.refreshCLI()
                }
                .disabled(controller.cliInstallState.isInstalling)

                Button("Installation Guide") {
                    NSWorkspace.shared.open(AdeckDaemonLarkCLI.officialDocsURL)
                }

                if controller.cliInstallState.isInstalling {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            switch controller.cliInstallState {
            case .installing:
                Text("Installing @larksuite/cli globally via npm… This may take a minute.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .failed(let message):
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            case .idle, .installed:
                EmptyView()
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// QR-setup status panel showing the scannable QR code, verification code,
/// provisioning progress, permissions audit, and bot ready summary.
struct AdeckDaemonFeishuQRStatusView: View {
    @ObservedObject var controller: AdeckDaemonFeishuSetupController
    @Binding var copiedLink: Bool

    var body: some View {
        switch controller.qrSetupState {
        case .idle:
            EmptyView()

        case .starting:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("Generating Feishu bot creation QR code…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") {
                    controller.cancelQRBotSetup()
                }
            }
            .padding(10)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))

        case .awaitingScan(let url, let userCode):
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 14) {
                    if let qrImage = Self.makeQRCodeImage(for: url.absoluteString) {
                        Image(nsImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 156, height: 156)
                            .padding(10)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Color.black.opacity(0.08), lineWidth: 1)
                            )
                            .contextMenu {
                                Button {
                                    _ = AdeckImageClipboard.copyImage(qrImage)
                                } label: {
                                    Label(String(localized: "Copy Image"), systemImage: "doc.on.doc")
                                }
                            }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Scan with Feishu to create the bot")
                            .font(.subheadline.weight(.semibold))
                        Text("Open Feishu on your phone and scan this QR code, or open the setup link in your browser. Permissions and credentials will be configured automatically once you confirm.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if let userCode, !userCode.isEmpty {
                            HStack(spacing: 6) {
                                Text("Verification Code:")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(verbatim: userCode)
                                    .font(.caption.monospaced().weight(.semibold))
                                    .textSelection(.enabled)
                            }
                        }

                        HStack(spacing: 8) {
                            Button("Open in Browser") {
                                NSWorkspace.shared.open(url)
                            }
                            Button(copiedLink ? "Copied" : "Copy Link") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(url.absoluteString, forType: .string)
                                copiedLink = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                    copiedLink = false
                                }
                            }
                            Button("Cancel", role: .destructive) {
                                controller.cancelQRBotSetup()
                            }
                        }

                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Waiting for confirmation in Feishu…")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Text(verbatim: url.absoluteString)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            .padding(12)
            .background(AdeckHighlight.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

        case .provisioning(let step):
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(step)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(10)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))

        case .completed(let result):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    if let botName = result.botName, !botName.isEmpty {
                        Text("Bot Ready: \(botName)")
                            .font(.subheadline.weight(.semibold))
                    } else {
                        Text("Bot Profile Configured")
                            .font(.subheadline.weight(.semibold))
                    }
                }

                if let appID = result.appID, !appID.isEmpty {
                    Text(verbatim: "App ID: \(appID)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                if let audit = result.scopeAudit {
                    if audit.allRequiredGranted {
                        Text("Permissions: \(audit.grantedRequiredCount)/\(AdeckDaemonFeishuScopeAudit.requiredTenantScopes.count) required bot permissions granted.")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Missing required bot permissions: \(audit.missingRequiredScopes.joined(separator: ", "))")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .textSelection(.enabled)
                            if let authURL = result.consoleAuthURL {
                                Button("Open Feishu Permission Console") {
                                    NSWorkspace.shared.open(authURL)
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }

                if result.registeredCommandCount > 0 {
                    Text("Slash commands synced: \(result.registeredCommandCount)/\(result.totalCommandCount).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .background(Color.green.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))

        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                Button("Retry") {
                    controller.startQRBotSetup()
                }
                .controlSize(.small)
            }
            .padding(10)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private static func makeQRCodeImage(for string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let transformed = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(transformed, from: transformed.extent) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: 156, height: 156))
    }
}
#endif
