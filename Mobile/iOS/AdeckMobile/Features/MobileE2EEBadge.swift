import SwiftUI
import UIKit

/// Plain-language connection mode shown inside the interactive E2EE explanation popover.
enum MobileE2EEConnectionMode: Equatable, Sendable {
    case p2p
    case relay
    case ready

    init(deviceTransport: MobileDevicePeerSession.Transport) {
        switch deviceTransport {
        case .p2p:
            self = .p2p
        case .wsRelay:
            self = .relay
        case .none:
            self = .ready
        }
    }

    init(rawTransport: String) {
        switch rawTransport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "p2p":
            self = .p2p
        case "":
            self = .ready
        default:
            self = .relay
        }
    }
}

/// Pure view model backing `MobileE2EEBadge`'s plain-language explanation popover.
struct MobileE2EEInfoModel: Equatable, Sendable {
    let mode: MobileE2EEConnectionMode
    let fingerprint: String?

    var trimmedFingerprint: String? {
        guard let fingerprint else { return nil }
        let trimmed = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var title: String {
        String(localized: "End-to-End Encryption (E2EE)")
    }

    var summary: String {
        String(
            localized: "Everything sent between your phone and remote host — terminal output, AI chats, and files — is locked before leaving each device and can only be opened on your own devices."
        )
    }

    var serverNote: String {
        String(
            localized: "Even when traffic goes through a relay server, the server only forwards locked data and cannot read it."
        )
    }

    var connectionNote: String {
        switch mode {
        case .p2p:
            return String(localized: "Current connection: Direct encrypted link to your remote host.")
        case .relay:
            return String(localized: "Current connection: Encrypted relay — the server cannot see your data.")
        case .ready:
            return String(localized: "Connects directly to your remote host when possible, or automatically uses an encrypted relay.")
        }
    }

    func pillText(showP2PTag: Bool = true) -> String {
        if showP2PTag, mode == .p2p {
            return "E2EE · P2P"
        }
        return "E2EE"
    }
}

/// Reusable clickable E2EE badge for iOS navigation headers, toolbars, and settings cards.
/// Tapping opens a plain-language explanation popover anchored to the badge.
struct MobileE2EEBadge: View {
    enum Style {
        case compact
        case toolbar
        case settings
    }

    let mode: MobileE2EEConnectionMode
    var fingerprint: String? = nil
    var style: Style = .compact
    var showP2PTag: Bool = true

    @State private var showingInfo = false
    @State private var copiedFingerprint = false
    @State private var copyResetTask: Task<Void, Never>?

    private var model: MobileE2EEInfoModel {
        MobileE2EEInfoModel(mode: mode, fingerprint: fingerprint)
    }

    var body: some View {
        Button {
            MobileHaptics.light()
            showingInfo = true
        } label: {
            pillLabel
        }
        .buttonStyle(.plain)
        .contentShape(Capsule())
        .accessibilityLabel(Text(model.title))
        .accessibilityHint(Text(String(localized: "Tap to learn what E2EE means.")))
        .contextMenu {
            Button {
                showingInfo = true
            } label: {
                Label(String(localized: "What Does E2EE Mean?"), systemImage: "lock.shield")
            }
            if let fp = model.trimmedFingerprint {
                Button {
                    copyFingerprint(fp)
                } label: {
                    Label(String(localized: "Copy Safety Code"), systemImage: "doc.on.doc")
                }
            }
        }
        .popover(isPresented: $showingInfo, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
            popoverBody
                .presentationCompactAdaptation(.popover)
                .presentationBackground(Theme.surface)
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private var pillLabel: some View {
        HStack(spacing: iconSpacing) {
            Image(systemName: "lock.fill")
                .font(.system(size: iconFontSize, weight: .semibold))
            Text(verbatim: model.pillText(showP2PTag: showP2PTag))
                .font(.system(size: textFontSize, weight: .bold, design: .monospaced))
        }
        .foregroundStyle(Theme.success)
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .background(Theme.success.opacity(backgroundOpacity))
        .overlay(
            Capsule()
                .strokeBorder(Theme.success.opacity(0.28), lineWidth: 0.75)
        )
        .clipShape(Capsule())
        .fixedSize(horizontal: true, vertical: false)
    }

    private var iconSpacing: CGFloat {
        switch style {
        case .compact: 2
        case .toolbar: 3
        case .settings: 4
        }
    }

    private var iconFontSize: CGFloat {
        switch style {
        case .compact: 8.5
        case .toolbar: 9
        case .settings: 10
        }
    }

    private var textFontSize: CGFloat {
        switch style {
        case .compact: 9
        case .toolbar: 10
        case .settings: 10.5
        }
    }

    private var horizontalPadding: CGFloat {
        switch style {
        case .compact: 5.5
        case .toolbar: 7
        case .settings: 8
        }
    }

    private var verticalPadding: CGFloat {
        switch style {
        case .compact: 1.5
        case .toolbar: 3
        case .settings: 3
        }
    }

    private var backgroundOpacity: Double {
        switch style {
        case .compact, .settings: 0.14
        case .toolbar: 0.15
        }
    }

    private var popoverBody: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 7) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.success)
                Text(model.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Spacer(minLength: 0)
            }

            Text(model.summary)
                .font(.system(size: 13))
                .foregroundStyle(Theme.textPrimary)
                .lineSpacing(2.5)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 7) {
                bulletRow(model.serverNote)
                bulletRow(model.connectionNote)
            }

            if let fp = model.trimmedFingerprint {
                Rectangle()
                    .fill(Theme.border)
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 5) {
                    Text(String(localized: "This Remote Host's Safety Code"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                    Text(
                        String(
                            localized: "Compare this code in Adeck on your remote host to make sure you're connected to the right server."
                        )
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Text(verbatim: fp)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button {
                            copyFingerprint(fp)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: copiedFingerprint ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(copiedFingerprint ? String(localized: "Copied") : String(localized: "Copy"))
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(copiedFingerprint ? Theme.success : Theme.accentForeground)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Theme.surfaceDeep)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Theme.border, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
        .padding(16)
        .frame(width: 300)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func bulletRow(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.success)
                .padding(.top, 2)
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.textSecondary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func copyFingerprint(_ fp: String) {
        UIPasteboard.general.string = fp
        MobileHaptics.success()
        copiedFingerprint = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copiedFingerprint = false
        }
    }
}
