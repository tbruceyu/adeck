import SwiftUI
import UIKit

/// Descriptor for a license or attribution document bundled in AdeckMobile.app.
struct MobileLicenseDocument: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let licenseBadge: String
    let resourceName: String
    let subdirectory: String
    let projectURL: URL?

    var bundleURL: URL? {
        Bundle.main.url(forResource: resourceName, withExtension: nil, subdirectory: subdirectory)
    }

    func loadText() -> String {
        if let url = bundleURL,
           let content = try? String(contentsOf: url, encoding: .utf8),
           !content.isEmpty
        {
            return content
        }
        let upstream = projectURL.map { "\nUpstream: \($0.absoluteString)" } ?? ""
        return "\(title) (\(licenseBadge))\(upstream)\n\nFull license files are available at https://github.com/tbruceyu/adeck"
    }

    static let coreDocuments: [MobileLicenseDocument] = [
        MobileLicenseDocument(
            id: "adeck-license",
            title: "Adeck",
            subtitle: "LICENSE",
            licenseBadge: "Apache-2.0",
            resourceName: "LICENSE",
            subdirectory: "Licenses",
            projectURL: URL(string: "https://github.com/tbruceyu/adeck")
        ),
        MobileLicenseDocument(
            id: "adeck-notice",
            title: "Notices & Attributions",
            subtitle: "NOTICE",
            licenseBadge: "NOTICE",
            resourceName: "NOTICE",
            subdirectory: "Licenses",
            projectURL: URL(string: "https://github.com/tbruceyu/adeck")
        ),
        MobileLicenseDocument(
            id: "third-party-compliance",
            title: "Third-Party Compliance",
            subtitle: "THIRD_PARTY_NOTICES.md",
            licenseBadge: "Guide",
            resourceName: "THIRD_PARTY_NOTICES.md",
            subdirectory: "Licenses",
            projectURL: URL(string: "https://github.com/tbruceyu/adeck")
        ),
    ]

    static let upstreamDocuments: [MobileLicenseDocument] = [
        MobileLicenseDocument(
            id: "ghostty-license",
            title: "Ghostty",
            subtitle: "macOS Terminal Core",
            licenseBadge: "MIT",
            resourceName: "Ghostty-LICENSE.txt",
            subdirectory: "Licenses",
            projectURL: URL(string: "https://github.com/ghostty-org/ghostty")
        ),
        MobileLicenseDocument(
            id: "winc-license",
            title: "Winc",
            subtitle: "Text, Diff & Markdown Engine",
            licenseBadge: "Apache-2.0",
            resourceName: "Winc-LICENSE.txt",
            subdirectory: "Licenses",
            projectURL: URL(string: "https://github.com/DEEIX-AI/Winc")
        ),
        MobileLicenseDocument(
            id: "winc-notice",
            title: "Winc Notice",
            subtitle: "Apache 2.0 Attribution",
            licenseBadge: "Apache-2.0",
            resourceName: "Winc-NOTICE.txt",
            subdirectory: "Licenses",
            projectURL: URL(string: "https://winc.si")
        ),
    ]

    static let fontDocuments: [MobileLicenseDocument] = [
        MobileLicenseDocument(
            id: "font-fira-code",
            title: "Fira Code",
            subtitle: "FiraCode-OFL.txt",
            licenseBadge: "OFL-1.1",
            resourceName: "FiraCode-OFL.txt",
            subdirectory: "OrcaTerminal/fonts",
            projectURL: URL(string: "https://github.com/tonsky/FiraCode")
        ),
        MobileLicenseDocument(
            id: "font-geist-mono",
            title: "Geist Mono",
            subtitle: "GeistMono-OFL.txt",
            licenseBadge: "OFL-1.1",
            resourceName: "GeistMono-OFL.txt",
            subdirectory: "OrcaTerminal/fonts",
            projectURL: URL(string: "https://github.com/vercel/geist-font")
        ),
        MobileLicenseDocument(
            id: "font-jetbrains-mono",
            title: "JetBrains Mono",
            subtitle: "JetBrainsMono-OFL.txt",
            licenseBadge: "OFL-1.1",
            resourceName: "JetBrainsMono-OFL.txt",
            subdirectory: "OrcaTerminal/fonts",
            projectURL: URL(string: "https://github.com/JetBrains/JetBrainsMono")
        ),
        MobileLicenseDocument(
            id: "font-noto-symbols",
            title: "Noto Sans Symbols 2",
            subtitle: "NotoSansSymbols2-OFL.txt",
            licenseBadge: "OFL-1.1",
            resourceName: "NotoSansSymbols2-OFL.txt",
            subdirectory: "OrcaTerminal/fonts",
            projectURL: URL(string: "https://github.com/notofonts/symbols")
        ),
        MobileLicenseDocument(
            id: "font-nerd-symbols",
            title: "Symbols Nerd Font Mono",
            subtitle: "SymbolsNerdFontMono-OFL.txt",
            licenseBadge: "OFL-1.1",
            resourceName: "SymbolsNerdFontMono-OFL.txt",
            subdirectory: "OrcaTerminal/fonts",
            projectURL: URL(string: "https://github.com/ryanoasis/nerd-fonts")
        ),
    ]
}

struct OpenSourceLicensesView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                summaryCard
                licenseGroup(
                    header: "Adeck & Compliance",
                    documents: MobileLicenseDocument.coreDocuments
                )
                licenseGroup(
                    header: "Upstream Engines",
                    documents: MobileLicenseDocument.upstreamDocuments
                )
                licenseGroup(
                    header: "Bundled Font Software",
                    documents: MobileLicenseDocument.fontDocuments
                )
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 32)
        }
        .background(Theme.groupedBg.ignoresSafeArea())
        .navigationTitle("Licenses & Notices")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    private var summaryCard: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("Adeck")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text("Apache-2.0")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.accentForeground)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Theme.accent.opacity(0.12))
                        .clipShape(Capsule())
                }

                Text("Adeck's original work is licensed under the Apache License, Version 2.0 (Apache-2.0). Third-party engines, libraries, and fonts remain under their respective open-source licenses.")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(verbatim: "Copyright © 2026 Adeck")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
    }

    private func licenseGroup(
        header: LocalizedStringKey,
        documents: [MobileLicenseDocument]
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            SettingsSectionHeader(title: header)

            SettingsCard {
                VStack(spacing: 0) {
                    ForEach(Array(documents.enumerated()), id: \.element.id) { index, doc in
                        if index > 0 {
                            SettingsHairline(leadingInset: 16)
                        }
                        NavigationLink {
                            MobileLicenseDetailView(document: doc)
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(localizedTitle(for: doc))
                                        .font(.system(size: 15, weight: .regular))
                                        .foregroundStyle(Theme.textPrimary)
                                    Text(localizedSubtitle(for: doc))
                                        .font(.system(size: 12))
                                        .foregroundStyle(Theme.textTertiary)
                                }

                                Spacer(minLength: 8)

                                Text(doc.licenseBadge)
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(Theme.textSecondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Theme.surfaceDeep)
                                    .clipShape(Capsule())

                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Theme.textTertiary.opacity(0.75))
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
    }

    private func localizedTitle(for doc: MobileLicenseDocument) -> String {
        switch doc.id {
        case "adeck-notice": return String(localized: "Notices & Attributions")
        case "third-party-compliance": return String(localized: "Third-Party Compliance")
        case "winc-notice": return String(localized: "Winc Notice")
        default: return doc.title
        }
    }

    private func localizedSubtitle(for doc: MobileLicenseDocument) -> String {
        switch doc.id {
        case "ghostty-license": return String(localized: "macOS Terminal Core")
        case "winc-license": return String(localized: "Text, Diff & Markdown Engine")
        case "winc-notice": return String(localized: "Apache 2.0 Attribution")
        default: return doc.subtitle
        }
    }
}

struct MobileLicenseDetailView: View {
    let document: MobileLicenseDocument
    @Environment(\.openURL) private var openURL
    @State private var copied = false
    @State private var contentText: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Text(document.licenseBadge)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.accentForeground)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Theme.accent.opacity(0.12))
                        .clipShape(Capsule())

                    if let projectURL = document.projectURL {
                        Button {
                            openURL(projectURL)
                        } label: {
                            Label(String(localized: "Project Website"), systemImage: "safari")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Theme.accentForeground)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Text(contentText)
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Theme.groupedCard)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.groupedCardBorder, lineWidth: 0.75)
                    )
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .background(Theme.groupedBg.ignoresSafeArea())
        .navigationTitle(document.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = contentText
                    MobileHaptics.light()
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .foregroundStyle(Theme.accentForeground)
                }
                .accessibilityLabel(String(localized: "Copy License Text"))
            }
        }
        .onAppear {
            if contentText.isEmpty {
                contentText = document.loadText()
            }
        }
    }
}
