import SwiftUI

protocol ConfigurationErrorsViewModel: ObservableObject {
    var errors: [String] { get set }
}

struct ConfigurationErrorsView<ViewModel: ConfigurationErrorsViewModel>: View {
    @ObservedObject var model: ViewModel

    var body: some View {
        VStack {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.yellow)
                    .font(.system(size: 52))
                    .padding()
                    .frame(alignment: .center)

                Text("""
                    ^[\(model.errors.count) error(s) were](inflect: true) found while loading the configuration. \
                    Please review the errors below and reload your configuration or ignore the erroneous lines.
                    """)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }

            GeometryReader { geo in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(model.errors.enumerated()), id: \.offset) { _, error in
                            Text(error)
                                .lineLimit(nil)
                                .font(.system(size: 12).monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .contextMenu {
                                    Button {
                                        copyToPasteboard(error)
                                    } label: {
                                        Label("Copy Error", systemImage: "doc.on.doc")
                                    }
                                    Button {
                                        copyAllErrors()
                                    } label: {
                                        Label("Copy All Errors", systemImage: "doc.on.clipboard")
                                    }
                                }
                        }

                        Spacer()
                    }
                    .padding(.all)
                    .frame(minHeight: geo.size.height)
                    .background(Color(.controlBackgroundColor))
                }
            }

            HStack(spacing: 8) {
                Button("Copy All") { copyAllErrors() }
                if configFileURL != nil {
                    Button("Open Config File") { openConfigFile() }
                    Button("Reveal Config") { revealConfigFile() }
                }
                Spacer()
                Button("Ignore") { model.errors = [] }
                    .keyboardShortcut(.cancelAction)
                Button("Reload Configuration") { reloadConfig() }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            .padding([.bottom, .horizontal])
        }
        .frame(minWidth: 560, maxWidth: 960, minHeight: 270)
    }

    private var configFileURL: URL? {
        guard let delegate = NSApplication.shared.delegate as? AppDelegate else { return nil }
        return delegate.configFileURL()
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func copyAllErrors() {
        copyToPasteboard(model.errors.joined(separator: "\n"))
    }

    private func openConfigFile() {
        if let url = configFileURL, FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
            return
        }
        if let delegate = NSApplication.shared.delegate as? AppDelegate {
            delegate.openConfig(nil)
        }
    }

    private func revealConfigFile() {
        guard let url = configFileURL else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.deletingLastPathComponent().path)
        }
    }

    private func reloadConfig() {
        guard let delegate = NSApplication.shared.delegate as? AppDelegate else { return }
        delegate.reloadConfig(nil)
    }
}
