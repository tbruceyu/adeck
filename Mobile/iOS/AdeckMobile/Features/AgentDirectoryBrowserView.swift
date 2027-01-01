import SwiftUI

struct AgentDirectoryBrowserView: View {
    @ObservedObject var store: MobileStore
    let deviceID: String
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var requestedPath: String?
    @State private var includeHidden = false
    @State private var retryID = 0
    @State private var listing: RemoteDirectoryListing?
    @State private var phase = Phase.loading

    private enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    private struct LoadRequest: Hashable {
        let path: String?
        let includeHidden: Bool
        let retryID: Int
    }

    private var loadRequest: LoadRequest {
        LoadRequest(path: requestedPath, includeHidden: includeHidden, retryID: retryID)
    }

    var body: some View {
        List {
            if let listing {
                Section("Current Directory") {
                    HStack(spacing: 8) {
                        Text(listing.path)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(Theme.textPrimary)
                            .textSelection(.enabled)
                        Spacer(minLength: 4)
                        if phase == .loading {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
            }

            Section {
                Toggle("Show Hidden Directories", isOn: $includeHidden)
                    .listRowBackground(Theme.surface)
            }

            if case .failed(let message) = phase {
                Section {
                    ErrorBannerView(message: message, onRetry: { retryID += 1 })
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        .listRowBackground(Color.clear)
                }
            }

            if let listing {
                Section("Directories") {
                    if let parentPath = listing.parent_path {
                        directoryButton(
                            title: String(localized: "Parent Directory"),
                            path: parentPath,
                            systemImage: "arrow.up.folder"
                        )
                        .listRowBackground(Theme.surface)
                    }

                    ForEach(listing.entries) { entry in
                        directoryButton(
                            title: entry.name,
                            path: entry.path,
                            systemImage: "folder.fill"
                        )
                        .listRowBackground(Theme.surface)
                    }

                    if listing.entries.isEmpty {
                        Text("No subdirectories found.")
                            .foregroundStyle(Theme.textSecondary)
                            .listRowBackground(Theme.surface)
                    }
                }
            } else if phase == .loading {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Loading directories…")
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .listRowBackground(Theme.surface)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle("Choose Directory")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Confirm") {
                    guard let listing else { return }
                    MobileHaptics.light()
                    onSelect(listing.path)
                    dismiss()
                }
                .disabled(listing == nil || phase == .loading)
            }
        }
        .task(id: loadRequest) {
            await load(loadRequest)
        }
    }

    private func directoryButton(title: String, path: String, systemImage: String) -> some View {
        Button {
            requestedPath = path
        } label: {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .foregroundStyle(Theme.textPrimary)
                    Text(path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private func load(_ request: LoadRequest) async {
        guard let api = store.api else {
            phase = .failed(String(localized: "Unable to connect. Check your connection and try again."))
            return
        }

        phase = .loading
        do {
            let value = try await api.directories(
                deviceID: deviceID,
                path: request.path,
                includeHidden: request.includeHidden
            )
            guard !Task.isCancelled, loadRequest == request else { return }
            listing = value
            phase = .loaded
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            guard !Task.isCancelled, loadRequest == request else { return }
            phase = .failed(error.localizedDescription)
            store.handleUnauthorizedIfNeeded(error)
        }
    }
}
