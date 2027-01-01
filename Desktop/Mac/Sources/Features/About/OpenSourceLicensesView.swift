import AdeckHUD
import AppKit
import SwiftUI

/// Descriptor for a license or third-party attribution document bundled in Adeck.app.
struct OpenSourceLicenseDocument: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let licenseBadge: String
    let fileName: String
    let isMarkdown: Bool
    let projectURL: URL?

    var bundleURL: URL? {
        Bundle.main.url(forResource: fileName, withExtension: nil, subdirectory: "Licenses")
    }

    func loadRawText() -> String {
        if let url = bundleURL, let content = try? String(contentsOf: url, encoding: .utf8), !content.isEmpty {
            return content
        }
        return fallbackMarkdown
    }

    private var fallbackMarkdown: String {
        let projectLine = projectURL.map { "\n- **Upstream**: \($0.absoluteString)" } ?? ""
        return """
        # \(title)

        - **License**: `\(licenseBadge)`\(projectLine)

        The bundled license file (`Licenses/\(fileName)`) was not found in this build.
        View the canonical document in the Adeck repository: https://github.com/tbruceyu/adeck
        """
    }

    static let allDocuments: [OpenSourceLicenseDocument] = [
        OpenSourceLicenseDocument(
            id: "adeck-license",
            title: "Adeck",
            subtitle: "LICENSE",
            licenseBadge: "Apache-2.0",
            fileName: "LICENSE",
            isMarkdown: false,
            projectURL: URL(string: "https://github.com/tbruceyu/adeck")
        ),
        OpenSourceLicenseDocument(
            id: "adeck-notice",
            title: "Notices & Attributions",
            subtitle: "NOTICE",
            licenseBadge: "NOTICE",
            fileName: "NOTICE",
            isMarkdown: false,
            projectURL: URL(string: "https://github.com/tbruceyu/adeck")
        ),
        OpenSourceLicenseDocument(
            id: "third-party-compliance",
            title: "Third-Party Compliance",
            subtitle: "THIRD_PARTY_NOTICES.md",
            licenseBadge: "Guide",
            fileName: "THIRD_PARTY_NOTICES.md",
            isMarkdown: true,
            projectURL: URL(string: "https://github.com/tbruceyu/adeck")
        ),
        OpenSourceLicenseDocument(
            id: "ghostty-license",
            title: "Ghostty",
            subtitle: "Terminal Core",
            licenseBadge: "MIT",
            fileName: "Ghostty-LICENSE.txt",
            isMarkdown: false,
            projectURL: URL(string: "https://github.com/ghostty-org/ghostty")
        ),
        OpenSourceLicenseDocument(
            id: "ghostty-notice",
            title: "Ghostty Notice",
            subtitle: "Upstream Attribution",
            licenseBadge: "MIT",
            fileName: "Ghostty-NOTICE.txt",
            isMarkdown: false,
            projectURL: URL(string: "https://ghostty.org")
        ),
        OpenSourceLicenseDocument(
            id: "winc-license",
            title: "Winc",
            subtitle: "Text, Diff & Markdown Engine",
            licenseBadge: "Apache-2.0",
            fileName: "Winc-LICENSE.txt",
            isMarkdown: false,
            projectURL: URL(string: "https://github.com/DEEIX-AI/Winc")
        ),
        OpenSourceLicenseDocument(
            id: "winc-notice",
            title: "Winc Notice",
            subtitle: "Apache 2.0 §4(d) Attribution",
            licenseBadge: "Apache-2.0",
            fileName: "Winc-NOTICE.txt",
            isMarkdown: false,
            projectURL: URL(string: "https://winc.si")
        ),
    ]
}

/// App-wide singleton window presenting Adeck's Apache-2.0 license and
/// third-party open-source attributions using the embedded Winc engine.
@MainActor
final class OpenSourceLicensesWindowController: NSWindowController, NSWindowDelegate {
    static let shared = OpenSourceLicensesWindowController()

    private var configObserver: NSObjectProtocol?

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 840, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Open Source Licenses")
        window.minSize = NSSize(width: 640, height: 420)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self

        configObserver = NotificationCenter.default.addObserver(
            forName: .ghosttyConfigDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.syncAppearance()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
    }

    func show() {
        guard let window else { return }
        syncAppearance()
        if window.contentView == nil || !(window.contentView is NSHostingView<OpenSourceLicensesView>) {
            window.contentView = NSHostingView(
                rootView: OpenSourceLicensesView(onClose: { [weak window] in
                    window?.performClose(nil)
                })
            )
        }
        if !window.isVisible {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        // Release the hosted Winc editor view when closed so no idle surface stays resident.
        window?.contentView = nil
    }

    private func syncAppearance() {
        guard let window else { return }
        if let appDelegate = NSApp.delegate as? AppDelegate {
            window.appearance = NSAppearance(ghosttyConfig: appDelegate.ghostty.config)
        }
    }
}

/// Read-only license and third-party notice browser backed by `WincEditorView`.
struct OpenSourceLicensesView: View {
    let onClose: () -> Void

    @Environment(\.openURL) private var openURL
    @State private var selectedID: String = OpenSourceLicenseDocument.allDocuments.first?.id ?? "adeck-license"
    @StateObject private var editorController = WincEditorController(fontSize: 13.0)
    @State private var copiedDocumentID: String?

    private var documents: [OpenSourceLicenseDocument] {
        OpenSourceLicenseDocument.allDocuments
    }

    private var selectedDocument: OpenSourceLicenseDocument {
        documents.first(where: { $0.id == selectedID }) ?? documents[0]
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detailPane
        }
        .frame(minWidth: 640, minHeight: 420)
        .onAppear {
            configureEditor()
            loadSelectedDocument()
        }
        .onChange(of: selectedID) { _, _ in
            copiedDocumentID = nil
            loadSelectedDocument()
        }
        .onExitCommand {
            onClose()
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Licenses & Notices"))
                    .font(.headline)
                Text(String(localized: "Adeck and third-party software attributions"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(documents) { doc in
                        sidebarRow(for: doc)
                    }
                }
                .padding(8)
            }
        }
        .frame(width: 236)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func sidebarRow(for doc: OpenSourceLicenseDocument) -> some View {
        let isSelected = doc.id == selectedID
        return Button {
            selectedID = doc.id
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(localizedDocumentTitle(doc))
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? AdeckHighlight.foreground : .primary)
                        .lineLimit(1)
                    Text(localizedDocumentSubtitle(doc))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(doc.licenseBadge)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(isSelected ? AdeckHighlight.foreground : .secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(isSelected ? AdeckHighlight.accent.opacity(0.16) : Color.primary.opacity(0.06))
                    )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? AdeckHighlight.accent.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(String(localized: "Copy License Text")) {
                copyDocument(doc)
            }
            if let url = doc.bundleURL {
                Button(String(localized: "Reveal in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            if let projectURL = doc.projectURL {
                Button(String(localized: "Open Project Website")) {
                    openURL(projectURL)
                }
            }
        }
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(localizedDocumentTitle(selectedDocument))
                            .font(.system(size: 14, weight: .semibold))
                        Text(selectedDocument.licenseBadge)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(AdeckHighlight.foreground)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(AdeckHighlight.accent.opacity(0.14), in: Capsule())
                    }
                    Text(selectedDocument.fileName)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                Spacer(minLength: 8)

                if let url = selectedDocument.bundleURL {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } label: {
                        Label(String(localized: "Reveal"), systemImage: "folder")
                    }
                    .controlSize(.small)
                    .help(String(localized: "Reveal bundled license file in Finder"))
                }

                if let projectURL = selectedDocument.projectURL {
                    Button {
                        openURL(projectURL)
                    } label: {
                        Label(String(localized: "Website"), systemImage: "safari")
                    }
                    .controlSize(.small)
                    .help(projectURL.absoluteString)
                }

                Button {
                    copyDocument(selectedDocument)
                } label: {
                    Label(
                        copiedDocumentID == selectedDocument.id
                            ? String(localized: "Copied")
                            : String(localized: "Copy"),
                        systemImage: copiedDocumentID == selectedDocument.id ? "checkmark" : "doc.on.doc"
                    )
                }
                .controlSize(.small)
                .help(String(localized: "Copy full license text"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            WincEditorView(controller: editorController)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func configureEditor() {
        editorController.setWordWrap(true)
        editorController.setMinimap(false)
        editorController.setStickyScroll(false)
    }

    private func loadSelectedDocument() {
        let doc = selectedDocument
        if let url = doc.bundleURL {
            let mode: WincEditorPreviewMode = doc.isMarkdown ? .preview : .source
            _ = editorController.openFile(path: url.path, initialMode: mode)
            editorController.setWordWrap(true)
            editorController.setMinimap(false)
            return
        }
        _ = editorController.openMarkdownText(
            doc.loadRawText(),
            baseDirectory: nil,
            inlineMode: false
        )
    }

    private func copyDocument(_ doc: OpenSourceLicenseDocument) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(doc.loadRawText(), forType: .string)
        copiedDocumentID = doc.id
        let copiedID = doc.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedDocumentID == copiedID {
                copiedDocumentID = nil
            }
        }
    }

    private func localizedDocumentTitle(_ doc: OpenSourceLicenseDocument) -> String {
        switch doc.id {
        case "adeck-notice": return String(localized: "Notices & Attributions")
        case "third-party-compliance": return String(localized: "Third-Party Compliance")
        case "ghostty-notice": return String(localized: "Ghostty Notice")
        case "winc-notice": return String(localized: "Winc Notice")
        default: return doc.title
        }
    }

    private func localizedDocumentSubtitle(_ doc: OpenSourceLicenseDocument) -> String {
        switch doc.id {
        case "ghostty-license": return String(localized: "Terminal Core")
        case "ghostty-notice": return String(localized: "Upstream Attribution")
        case "winc-license": return String(localized: "Text, Diff & Markdown Engine")
        case "winc-notice": return String(localized: "Apache 2.0 Attribution")
        default: return doc.subtitle
        }
    }
}
