import AdeckCore
import AdeckHUD
import SwiftUI

struct AboutView: View {
    @Environment(\.openURL) var openURL
    @State private var copiedVersionInfo = false

    private let githubURL = URL(string: "https://github.com/tbruceyu/adeck")
    private let docsURL = URL(string: "https://github.com/tbruceyu/adeck")

    /// Read canonical version, build, commit, and edition identity from the app bundle.
    private var buildInfo: AppBuildInfo { AppBuildInfo.current }
    private var build: String? { buildInfo.build }
    private var commit: String? { buildInfo.commit }
    private var shortCommit: String? { buildInfo.shortCommit }
    private var version: String? { buildInfo.shortVersion }
    private var edition: AppBuildEdition { CloudExtensionBootstrap.buildEdition }
    private var versionSummary: String {
        buildInfo.diagnosticSummary(includeFullCommit: true, edition: edition)
    }

    private enum VersionConfig {
        case stable(version: String)
        case tip(commit: String?)
        case other(String)
        case none

        init(version: String?) {
            guard let version else { self = .none; return }
            if version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil {
                self = .stable(version: version)
                return
            }
            if version.range(of: #"^[0-9a-f]{7,40}$"#, options: .regularExpression) != nil {
                self = .tip(commit: version)
                return
            }
            self = .other(version)
        }

        var url: URL? {
            switch self {
            case .stable(let version):
                let repo = AdeckUpdateFeed.releaseRepository(for: CloudExtensionBootstrap.buildEdition)
                return URL(string: "https://github.com/\(repo)/releases/tag/v\(version)")
            default:
                return nil
            }
        }
    }

    private var versionConfig: VersionConfig { VersionConfig(version: version) }

    private var copyright: String? { Bundle.main.infoDictionary?["NSHumanReadableCopyright"] as? String }

    // This creates a background style similar to the Apple "About My Mac" Window
    private struct VisualEffectBackground: NSViewRepresentable {
        let material: NSVisualEffectView.Material
        let blendingMode: NSVisualEffectView.BlendingMode
        let isEmphasized: Bool

        init(material: NSVisualEffectView.Material,
             blendingMode: NSVisualEffectView.BlendingMode = .behindWindow,
             isEmphasized: Bool = false) {
            self.material = material
            self.blendingMode = blendingMode
            self.isEmphasized = isEmphasized
        }

        func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
            nsView.material = material
            nsView.blendingMode = blendingMode
            nsView.isEmphasized = isEmphasized
        }

        func makeNSView(context: Context) -> NSVisualEffectView {
            let visualEffect = NSVisualEffectView()
            visualEffect.autoresizingMask = [.width, .height]
            return visualEffect
        }
    }

    var body: some View {
        VStack(alignment: .center) {
            CyclingIconView()

            VStack(alignment: .center, spacing: 32) {
                VStack(alignment: .center, spacing: 8) {
                    Text("Adeck")
                        .bold()
                        .font(.title)
                    Text("Fast, native, feature-rich terminal \nemulator pushing modern features.")
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .font(.caption)
                        .tint(.secondary)
                        .opacity(0.8)
                }
                .textSelection(.enabled)

                VStack(spacing: 2) {
                    switch versionConfig {
                    case .stable(let version):
                        PropertyRow(label: String(localized: "Version"), text: version, url: versionConfig.url)
                    case .tip:
                        PropertyRow(label: String(localized: "Version"), text: String(localized: "Tip Release"))
                    case .other(let v):
                        PropertyRow(label: String(localized: "Version"), text: v)
                    case .none:
                        EmptyView()
                    }
                    if let build {
                        PropertyRow(label: String(localized: "Build"), text: build)
                    }
                    if let commit, let shortCommit {
                        PropertyRow(
                            label: String(localized: "Commit"),
                            text: shortCommit,
                            url: buildInfo.commitURL,
                            tooltip: commit,
                            copyValue: commit
                        )
                    }
                    PropertyRow(
                        label: String(localized: "Edition"),
                        text: edition.rawValue
                    )
                }
                .frame(maxWidth: .infinity)
                .contextMenu {
                    Button(String(localized: "Copy Version Info")) {
                        copyToPasteboard(versionSummary)
                    }
                    if let commit {
                        Button(String(localized: "Copy Commit")) {
                            copyToPasteboard(commit)
                        }
                    }
                }

                HStack(spacing: 8) {
                    if let url = docsURL {
                        Button(String(localized: "Docs")) {
                            openURL(url)
                        }
                    }
                    if let url = githubURL {
                        Button(String(localized: "GitHub")) {
                            openURL(url)
                        }
                    }
                    Button(String(localized: "Licenses")) {
                        OpenSourceLicensesWindowController.shared.show()
                    }
                    .help(String(localized: "View open-source licenses and third-party notices"))
                    Button(copiedVersionInfo ? String(localized: "Copied") : String(localized: "Copy Version Info")) {
                        copyToPasteboard(versionSummary)
                        copiedVersionInfo = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedVersionInfo = false
                        }
                    }
                    .help(versionSummary)
                }

                if edition == .standalone {
                    Button(String(localized: "Upgrade to Official (Cloud)")) {
                        NotificationCenter.default.post(name: .upgradeToOfficialEdition, object: nil)
                    }
                    .controlSize(.small)
                }

                if let copy = self.copyright, !copy.isEmpty {
                    Text(copy)
                        .font(.caption)
                        .textSelection(.enabled)
                        .tint(.secondary)
                        .opacity(0.8)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.top, 8)
        .padding(32)
        .frame(minWidth: 280)
        .background(VisualEffectBackground(material: .underWindowBackground).ignoresSafeArea())
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private struct PropertyRow: View {
        private let label: String
        private let text: String
        private let url: URL?
        private let tooltip: String?
        private let copyValue: String?

        init(
            label: String,
            text: String,
            url: URL? = nil,
            tooltip: String? = nil,
            copyValue: String? = nil
        ) {
            self.label = label
            self.text = text
            self.url = url
            self.tooltip = tooltip
            self.copyValue = copyValue
        }

        @ViewBuilder private var textView: some View {
            Text(text)
                .frame(width: 125, alignment: .leading)
                .padding(.leading, 2)
                .tint(.secondary)
                .opacity(0.8)
                .monospaced()
                .help(tooltip ?? text)
        }

        var body: some View {
            HStack(spacing: 4) {
                Text(label)
                    .frame(width: 126, alignment: .trailing)
                    .padding(.trailing, 2)
                if let url {
                    Link(destination: url) {
                        textView
                    }
                } else {
                    textView
                }
            }
            .font(.callout)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity)
            .contextMenu {
                Button(String(localized: "Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(copyValue ?? text, forType: .string)
                }
            }
        }
    }
}

struct AboutView_Previews: PreviewProvider {
    static var previews: some View {
        AboutView()
    }
}
