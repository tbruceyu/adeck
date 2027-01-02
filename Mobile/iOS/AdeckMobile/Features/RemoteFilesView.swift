import AVKit
import QuickLook
import SwiftUI
import UIKit
import WebKit

struct RemoteFilesView: View {
    @ObservedObject var store: MobileStore
    @Binding var selectedDeviceID: String?
    var embeddedInNavigationStack: Bool = false

    @State private var currentPath: String?

    init(
        store: MobileStore,
        selectedDeviceID: Binding<String?>,
        embeddedInNavigationStack: Bool = false,
        initialPath: String? = nil
    ) {
        self.store = store
        self._selectedDeviceID = selectedDeviceID
        self.embeddedInNavigationStack = embeddedInNavigationStack
        let trimmed = initialPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        self._currentPath = State(initialValue: (trimmed?.isEmpty == false) ? trimmed : nil)
    }
    @State private var includeHidden = false
    @State private var searchText = ""
    @State private var listing: RemoteFileListing?
    @State private var loading = false
    @State private var loadingMore = false
    @State private var error: String?
    @State private var oversizedFile: RemoteFileEntry?
    @State private var reloadToken = 0
    @State private var loadGeneration: UInt64 = 0
    @State private var paginationTask: Task<Void, Never>?

    private static let byteCountFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    private var onlineDevices: [RemoteDevice] { store.devices.filter(\.online) }
    private var selectedDevice: RemoteDevice? {
        guard let selectedDeviceID else { return nil }
        return store.devices.first { $0.id == selectedDeviceID }
    }

    private var filteredEntries: [RemoteFileEntry] {
        let entries = listing?.entries ?? []
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entries }
        return entries.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    private var quickJumpShortcuts: [(String, String)] {
        guard let activePath = currentPath ?? listing?.path else { return [] }
        // Derive user's home directory if currentPath is under /Users/<name>
        let components = activePath.split(separator: "/")
        var shortcuts: [(String, String)] = []
        if components.count >= 2 && components[0] == "Users" {
            let home = "/Users/\(components[1])"
            shortcuts.append((String(localized: "Home"), home))
            shortcuts.append((String(localized: "Desktop"), home + "/Desktop"))
            shortcuts.append((String(localized: "Downloads"), home + "/Downloads"))
            shortcuts.append((String(localized: "Documents"), home + "/Documents"))
            shortcuts.append((String(localized: "Movies"), home + "/Movies"))
        } else {
            shortcuts.append((String(localized: "Home"), ""))
        }
        if let deviceID = selectedDeviceID,
           let catalog = store.agents.catalogs[deviceID] {
            for project in catalog.common_project_directories.prefix(4) {
                let label = URL(fileURLWithPath: project.path).lastPathComponent
                if !shortcuts.contains(where: { $0.1 == project.path }) {
                    shortcuts.append((label.isEmpty ? project.path : label, project.path))
                }
            }
        }
        return shortcuts
    }

    private struct QueryKey: Equatable {
        let deviceID: String?
        let online: Bool
        let path: String?
        let includeHidden: Bool
        let reloadToken: Int
    }

    private var queryKey: QueryKey {
        QueryKey(
            deviceID: selectedDeviceID,
            online: selectedDevice?.online == true,
            path: currentPath,
            includeHidden: includeHidden,
            reloadToken: reloadToken
        )
    }

    var body: some View {
        Group {
            if embeddedInNavigationStack {
                filesRootContent
                    .navigationTitle("Files")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar(.visible, for: .navigationBar)
            } else {
                NavigationStack {
                    filesRootContent
                        .toolbar(.hidden, for: .navigationBar)
                }
            }
        }
        .task(id: queryKey) {
            await loadDirectory(reset: true)
        }
        .onChange(of: selectedDeviceID) { _, _ in
            paginationTask?.cancel()
            paginationTask = nil
            loadGeneration &+= 1
            currentPath = nil
            listing = nil
            loading = selectedDevice?.online == true
            loadingMore = false
            error = nil
            searchText = ""
        }
        .alert(
            String(localized: "File Too Large"),
            isPresented: Binding(
                get: { oversizedFile != nil },
                set: { if !$0 { oversizedFile = nil } }
            )
        ) {
            Button(String(localized: "Done"), role: .cancel) {
                oversizedFile = nil
            }
        } message: {
            if let oversizedFile {
                Text("\(oversizedFile.name) (\(Self.formatBytes(oversizedFile.size))) exceeds the 1 GB transfer limit.")
            } else {
                Text("Files larger than 1 GB cannot be transferred.")
            }
        }
    }

    private var filesRootContent: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                if let selectedDevice {
                    if selectedDevice.online {
                        fileBrowserContent(device: selectedDevice)
                    } else {
                        offlineState
                    }
                } else {
                    deviceSelection
                }
            }
        }
        .navigationDestination(for: RemoteFileNavigationTarget.self) { target in
            RemoteFileViewerView(store: store, deviceID: target.deviceID, entry: target.entry)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 5) {
                    if !embeddedInNavigationStack {
                        Text("Files")
                            .font(.system(size: 29, weight: .bold))
                            .foregroundStyle(Theme.textPrimary)
                    }
                    if let selectedDevice {
                        deviceMenu(selectedDevice)
                    } else {
                        Text("Choose a remote host to browse its files")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                Spacer()
                if selectedDevice?.online == true {
                    HStack(spacing: 8) {
                        Menu {
                            ForEach(quickJumpShortcuts, id: \.1) { title, path in
                                Button {
                                    currentPath = path.isEmpty ? nil : path
                                    searchText = ""
                                } label: {
                                    Label(title, systemImage: "folder")
                                }
                            }
                            Divider()
                            Toggle(isOn: $includeHidden) {
                                Label(String(localized: "Show Hidden Files"), systemImage: "eye")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(Theme.textSecondary)
                                .frame(width: 38, height: 38)
                                .background(Theme.surface)
                                .clipShape(Circle())
                        }
                        .accessibilityLabel(Text("File browser options"))
                    }
                }
            }

            if selectedDevice?.online == true {
                HStack(spacing: 8) {
                    if let parentPath = listing?.parent_path {
                        Button {
                            currentPath = parentPath
                            searchText = ""
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(Theme.accent)
                                .frame(width: 28, height: 28)
                                .background(Theme.surface)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Parent Directory"))
                    }
                    Text(listing?.path ?? currentPath ?? "~")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer()
                    if loading {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(Theme.accent)
                    }
                }
                .frame(minHeight: 28)
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textTertiary)
                    TextField(String(localized: "Filter files in folder"), text: $searchText)
                        .font(.system(size: 14))
                        .foregroundStyle(Theme.textPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(listing == nil)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Theme.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(Theme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 12)
    }

    private func deviceMenu(_ selectedDevice: RemoteDevice) -> some View {
        Menu {
            ForEach(store.devices) { device in
                Button {
                    selectedDeviceID = device.id
                } label: {
                    if device.id == selectedDevice.id {
                        Label(device.name, systemImage: "checkmark")
                    } else {
                        Text(device.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(selectedDevice.online ? Theme.success : Theme.textTertiary)
                    .frame(width: 7, height: 7)
                Text(selectedDevice.name)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(selectedDevice.online ? Theme.success : Theme.textSecondary)
        }
        .accessibilityLabel(Text("Switch Remote Host"))
    }

    @ViewBuilder
    private func fileBrowserContent(device: RemoteDevice) -> some View {
        if listing == nil && error == nil {
            Spacer()
            VStack(spacing: 12) {
                ProgressView().tint(Theme.accent)
                Text("Loading files…")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
        } else if let error, listing == nil {
            Spacer()
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(Theme.danger)
                Text(error)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Button("Retry") { reloadToken += 1 }
                    .buttonStyle(.borderedProminent)
            }
            Spacer()
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    if let error {
                        ErrorBannerView(
                            message: error,
                            onRetry: { reloadToken += 1 },
                            onDismiss: { self.error = nil }
                        )
                    }

                    if filteredEntries.isEmpty {
                        ContentUnavailableView(
                            searchText.isEmpty ? "Empty Folder" : "No Matching Files",
                            systemImage: "folder",
                            description: Text(searchText.isEmpty
                                ? "This folder has no visible items."
                                : "Try a different filter term.")
                        )
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.top, 60)
                    } else {
                        ForEach(filteredEntries) { entry in
                            entryRow(entry, deviceID: device.id)
                        }
                        if listing?.has_more == true && searchText.isEmpty {
                            Button {
                                guard paginationTask == nil, !loadingMore else { return }
                                paginationTask = Task {
                                    await loadDirectory(reset: false)
                                    paginationTask = nil
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    if loadingMore { ProgressView().controlSize(.small) }
                                    Text("Load more")
                                        .font(.system(size: 14, weight: .semibold))
                                }
                                .foregroundStyle(Theme.accent)
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .card(cornerRadius: 14)
                            }
                            .buttonStyle(.plain)
                            .disabled(loadingMore || loading)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await loadDirectory(reset: true)
            }
        }
    }

    @ViewBuilder
    private func entryRow(_ entry: RemoteFileEntry, deviceID: String) -> some View {
        if entry.is_dir {
            Button {
                currentPath = entry.path
                searchText = ""
            } label: {
                rowBody(entry)
            }
            .buttonStyle(.plain)
        } else if entry.isOverLimit {
            Button {
                oversizedFile = entry
            } label: {
                rowBody(entry)
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink(value: RemoteFileNavigationTarget(deviceID: deviceID, entry: entry)) {
                rowBody(entry)
            }
            .buttonStyle(.plain)
        }
    }

    private func rowBody(_ entry: RemoteFileEntry) -> some View {
        HStack(spacing: 12) {
            IconTile(
                systemName: entry.kind.symbolName,
                size: 40,
                cornerRadius: 11,
                color: entry.isOverLimit ? Theme.textTertiary : entry.kind.accentColor,
                fill: Theme.surfaceRaised
            )
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(entry.isOverLimit ? Theme.textSecondary : Theme.textPrimary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if !entry.is_dir {
                        Text(Self.formatBytes(entry.size))
                        Text("·")
                    }
                    Text(Self.formatRelativeDate(entry.mtime))
                    if entry.isOverLimit {
                        Text("Over 1 GB")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.danger)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.danger.opacity(0.14))
                            .clipShape(Capsule())
                    } else if entry.willAttemptCompression {
                        Text("Compressed")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.accent.opacity(0.14))
                            .clipShape(Capsule())
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
            }
            Spacer(minLength: 8)
            Image(systemName: entry.isOverLimit ? "exclamationmark.circle" : "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(entry.isOverLimit ? Theme.danger : Theme.textTertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .card(cornerRadius: 14)
    }

    private var offlineState: some View {
        VStack {
            Spacer()
            ContentUnavailableView(
                "Remote host offline",
                systemImage: "server.rack",
                description: Text("Bring this remote host online to browse and stream its files.")
            )
            .foregroundStyle(Theme.textSecondary)
            Spacer()
        }
    }

    private var deviceSelection: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let storeError = store.error {
                    ErrorBannerView(
                        message: storeError,
                        onRetry: { Task { await store.refresh() } },
                        onDismiss: { store.error = nil }
                    )
                }
                if !store.hasLoadedDevices && store.devices.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView().tint(Theme.accent)
                        Text("Loading remote hosts…")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 96)
                } else if onlineDevices.isEmpty {
                    ContentUnavailableView(
                        "No remote hosts available",
                        systemImage: "server.rack",
                        description: Text("Bring a signed-in remote host online, then refresh to connect.")
                    )
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 80)
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        HStack(spacing: 8) {
                            if store.isLoadingDevices {
                                ProgressView().controlSize(.small).tint(.white)
                            }
                            Text("Refresh")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isLoadingDevices)
                    .frame(maxWidth: .infinity)
                } else {
                    Text("Connect to a remote host")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(Theme.textPrimary)
                    ForEach(onlineDevices) { device in
                        Button {
                            selectedDeviceID = device.id
                        } label: {
                            HStack(spacing: 14) {
                                IconTile(systemName: "desktopcomputer", size: 44, cornerRadius: 14)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(device.name)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(Theme.textPrimary)
                                    Text("Online")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(Theme.success)
                                }
                                Spacer()
                                Image(systemName: "arrow.right")
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .padding(16)
                            .card(cornerRadius: 18)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
        }
    }

    private func loadDirectory(reset: Bool) async {
        guard let api = store.api,
              let device = selectedDevice,
              device.online else { return }
        let requestedDeviceID = device.id
        let requestedPath = currentPath
        let requestedHidden = includeHidden
        if reset {
            paginationTask?.cancel()
            paginationTask = nil
            loadGeneration &+= 1
            loading = true
        } else {
            loadingMore = true
        }
        let capturedGeneration = loadGeneration
        defer {
            if reset {
                if loadGeneration == capturedGeneration {
                    loading = false
                }
            } else {
                loadingMore = false
            }
        }
        let offset = reset ? 0 : (listing?.entries.count ?? 0)
        do {
            let page = try await api.filesList(
                deviceID: requestedDeviceID,
                path: requestedPath ?? listing?.path,
                includeHidden: requestedHidden,
                offset: offset,
                limit: 200
            )
            guard !Task.isCancelled,
                  selectedDeviceID == requestedDeviceID,
                  currentPath == requestedPath,
                  includeHidden == requestedHidden,
                  loadGeneration == capturedGeneration else { return }
            if reset || listing == nil || listing?.path != page.path {
                listing = page
            } else if let existing = listing {
                listing = RemoteFileListing(
                    path: page.path,
                    parent_path: page.parent_path,
                    total_count: page.total_count,
                    has_more: page.has_more,
                    entries: existing.entries + page.entries
                )
            }
            error = nil
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            guard !Task.isCancelled,
                  selectedDeviceID == requestedDeviceID,
                  loadGeneration == capturedGeneration else { return }
            if let apiError = error as? RemoteAPIError, apiError.unauthorized {
                store.handle(error)
                return
            }
            // Keep requestedPath synchronized with the currently displayed listing on failed navigation.
            if reset, let displayedPath = listing?.path, currentPath != displayedPath {
                currentPath = displayedPath
            }
            self.error = error.localizedDescription
        }
    }

    static func formatBytes(_ bytes: UInt64) -> String {
        byteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }

    static func formatRelativeDate(_ timestamp: Double) -> String {
        guard timestamp > 0 else { return "" }
        return relativeDateFormatter.localizedString(for: Date(timeIntervalSince1970: timestamp), relativeTo: Date())
    }
}

// MARK: - Stable File Preview Navigation & Sheet Identity + Reload Policy

/// Stable `NavigationStack` destination carrying both `deviceID` and `entry` so
/// foreground `store.devices` refreshes never recreate `RemoteFileViewerView`.
struct RemoteFileNavigationTarget: Hashable, Sendable {
    let deviceID: String
    let entry: RemoteFileEntry
}

/// Stable `.sheet(item:)` payload for presenting `RemoteFileViewerView` from chat
/// threads or Bot conversations without losing `@State` when parent views refresh.
struct RemoteFilePreviewSheetTarget: Identifiable, Equatable, Sendable {
    let deviceID: String
    let filePath: String

    var id: String { "\(deviceID)::\(filePath)" }
}

enum RemoteFileViewerPhaseKind: Equatable, Sendable {
    case loading
    case mediaStreaming
    case textLoaded
    case imageLoaded
    case readyToDownload
    case failed
}

/// Pure, unit-testable reload policy for `RemoteFileViewerView`:
/// - Never automatically reloads when returning from iOS background.
/// - Never re-runs initial fetch when SwiftUI re-enters `.task(id:)` for an already-loaded token.
/// - Preserves existing preview content on screen during an explicit manual refresh.
enum RemoteFileViewerReloadPolicy {
    static func shouldExecutePrepare(loadedToken: Int?, currentToken: Int) -> Bool {
        loadedToken != currentToken
    }

    static func shouldAutoReloadOnForegroundResume(phase: RemoteFileViewerPhaseKind) -> Bool {
        false
    }

    static func shouldPreserveExistingContentDuringRefresh(
        phase: RemoteFileViewerPhaseKind,
        isManualRefresh: Bool
    ) -> Bool {
        guard isManualRefresh else { return false }
        switch phase {
        case .textLoaded, .imageLoaded, .mediaStreaming, .readyToDownload:
            return true
        case .loading, .failed:
            return false
        }
    }
}

// MARK: - File Viewer Lifecycle Owner

/// Keeps active downloads, AVPlayer instances, and temporary files alive across
/// TabView switches and cleans them up deterministically on view pop / deallocation.
@MainActor
private final class RemoteFileViewerLifecycle: ObservableObject {
    let transferClient = MobileFileTransferClient()
    var player: AVPlayer?
    var mediaLoader: RemoteMediaResourceLoader?
    var downloadTask: Task<Void, Never>?
    var tempFileURL: URL?

    func pauseForDisappear() {
        player?.pause()
    }

    func suspendForBackground() {
        player?.pause()
        mediaLoader?.suspendForBackground()
        transferClient.disconnectForBackground()
    }

    func teardown() {
        downloadTask?.cancel()
        downloadTask = nil
        player?.pause()
        player = nil
        mediaLoader?.stop()
        mediaLoader = nil
        transferClient.disconnect()
        if let url = tempFileURL {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            tempFileURL = nil
        }
    }

    deinit {
        let task = downloadTask
        let player = self.player
        let loader = mediaLoader
        let client = transferClient
        let fileURL = tempFileURL
        Task { @MainActor in
            task?.cancel()
            player?.pause()
            loader?.stop()
            client.disconnect()
            if let fileURL {
                try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
            }
        }
    }
}

// MARK: - File Viewer (AVPlayer Range Streaming / Image / Text / QuickLook / Share)

struct RemoteFileViewerView: View {
    @ObservedObject var store: MobileStore
    let deviceID: String
    let entry: RemoteFileEntry

    @StateObject private var lifecycle = RemoteFileViewerLifecycle()
    @Environment(\.scenePhase) private var scenePhase
    @State private var stat: RemoteFileStat?
    @State private var phase: Phase = .loading
    @State private var wasBackgrounded = false
    @State private var textPreview: String?
    @State private var textTruncated = false
    @State private var showRichPreview = true
    @State private var linkedFileTarget: RemoteFilePreviewSheetTarget?
    @State private var previewImage: UIImage?
    @State private var copiedImageFeedback = false
    @State private var copiedImageResetTask: Task<Void, Never>?
    @State private var steadyImageScale: CGFloat = 1.0
    @State private var gestureImageScale: CGFloat = 1.0
    @State private var downloadProgress: RemoteFileTransferProgress?
    @State private var downloadedResult: RemoteFileDownloadResult?
    @State private var isDownloading = false
    @State private var isRefreshing = false
    @State private var isManualRefreshPending = false
    @State private var loadedPrepareToken: Int?
    @State private var sharingURL: URL?
    @State private var quickLookURL: URL?
    @State private var actionError: String?
    @State private var prepareToken = 0

    private var transferClient: MobileFileTransferClient { lifecycle.transferClient }
    private var deviceE2EEFingerprint: String? {
        if store.deviceChannel.activeDeviceID == deviceID,
           let liveFP = store.deviceChannel.hostKeyFingerprint {
            return liveFP
        }
        return store.devices.first(where: { $0.id == deviceID })?.e2ee_key_fingerprint
    }
    private var effectiveImageScale: CGFloat {
        max(1.0, min(5.0, steadyImageScale * gestureImageScale))
    }

    init(store: MobileStore, deviceID: String, entry: RemoteFileEntry) {
        self.store = store
        self.deviceID = deviceID
        self.entry = entry
    }

    init(store: MobileStore, deviceID: String, filePath: String) {
        let name = URL(fileURLWithPath: filePath).lastPathComponent
        self.store = store
        self.deviceID = deviceID
        self.entry = RemoteFileEntry(
            name: name.isEmpty ? filePath : name,
            path: filePath,
            is_dir: false,
            hidden: name.hasPrefix("."),
            size: 0,
            mtime: 0,
            mime_type: nil,
            transferable: true
        )
    }

    private var fileExtension: String {
        URL(fileURLWithPath: entry.name).pathExtension.lowercased()
    }

    private var isMarkdownFile: Bool {
        fileExtension == "md" || fileExtension == "markdown"
    }

    private var isHTMLOrSVGFile: Bool {
        fileExtension == "html" || fileExtension == "htm" || fileExtension == "svg"
    }

    private var supportsVisualDocumentToggle: Bool {
        isMarkdownFile || isHTMLOrSVGFile
    }

    private enum Phase: Equatable {
        case loading
        case mediaStreaming
        case textLoaded
        case imageLoaded
        case readyToDownload
        case failed(String)

        var kind: RemoteFileViewerPhaseKind {
            switch self {
            case .loading: return .loading
            case .mediaStreaming: return .mediaStreaming
            case .textLoaded: return .textLoaded
            case .imageLoaded: return .imageLoaded
            case .readyToDownload: return .readyToDownload
            case .failed: return .failed
            }
        }
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                if let actionError {
                    ErrorBannerView(
                        message: actionError,
                        onRetry: { triggerManualRefresh() },
                        onDismiss: { self.actionError = nil }
                    )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                content
            }
        }
        .navigationTitle(entry.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 10) {
                    if !transferClient.transport.isEmpty {
                        HStack(spacing: 5) {
                            MobileE2EEBadge(
                                mode: MobileE2EEConnectionMode(rawTransport: transferClient.transport),
                                fingerprint: deviceE2EEFingerprint,
                                style: .toolbar,
                                showP2PTag: false
                            )

                            Text(transferClient.transport == "p2p" ? "P2P" : "Relay")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(transferClient.transport == "p2p" ? Theme.success : Theme.accent)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background((transferClient.transport == "p2p" ? Theme.success : Theme.accent).opacity(0.15))
                                .clipShape(Capsule())
                        }
                    }
                    Button {
                        triggerManualRefresh()
                    } label: {
                        if isRefreshing {
                            ProgressView()
                                .controlSize(.small)
                                .tint(Theme.accent)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(phase == .loading || isRefreshing)
                    .accessibilityLabel(Text(String(localized: "Refresh")))
                    .accessibilityIdentifier("remote-file-viewer-refresh-button")
                    if phase == .imageLoaded, let previewImage {
                        Button {
                            copyPreviewImage(previewImage)
                        } label: {
                            Image(systemName: copiedImageFeedback ? "checkmark" : "doc.on.doc")
                                .foregroundStyle(copiedImageFeedback ? Theme.success : Theme.accent)
                        }
                        .accessibilityLabel(Text(String(localized: "Copy Image")))
                    }
                    if isDownloading {
                        ProgressView()
                            .controlSize(.small)
                    } else if let result = downloadedResult {
                        Button {
                            sharingURL = result.fileURL
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel(Text("Share file"))
                    } else if let stat, stat.transferable {
                        Button {
                            if phase == .imageLoaded, shareCachedImageIfAvailable(stat: stat) {
                                return
                            }
                            startDiskDownload(stat: stat, autoShare: true)
                        } label: {
                            Image(systemName: phase == .imageLoaded ? "square.and.arrow.up" : "arrow.down.circle")
                        }
                        .accessibilityLabel(Text(phase == .imageLoaded ? "Share file" : "Download file"))
                    }
                }
            }
        }
        .task(id: prepareToken) {
            guard RemoteFileViewerReloadPolicy.shouldExecutePrepare(
                loadedToken: loadedPrepareToken,
                currentToken: prepareToken
            ) else {
                return
            }
            let manual = isManualRefreshPending
            isManualRefreshPending = false
            await prepare(isManualRefresh: manual)
        }
        .onReceive(NotificationCenter.default.publisher(for: .adeckDidSuspendBackgroundConnections)) { _ in
            lifecycle.suspendForBackground()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                wasBackgrounded = true
                lifecycle.pauseForDisappear()
            } else if newPhase == .active, wasBackgrounded {
                wasBackgrounded = false
                handleForegroundResume()
            }
        }
        .onDisappear {
            copiedImageResetTask?.cancel()
            copiedImageResetTask = nil
            lifecycle.pauseForDisappear()
        }
        .sheet(isPresented: Binding(
            get: { sharingURL != nil },
            set: { if !$0 { sharingURL = nil } }
        )) {
            if let sharingURL {
                ActivityShareSheet(items: [sharingURL])
                    .ignoresSafeArea()
            }
        }
        .sheet(isPresented: Binding(
            get: { quickLookURL != nil },
            set: { if !$0 { quickLookURL = nil } }
        )) {
            if let quickLookURL {
                QuickLookPreviewSheet(url: quickLookURL)
                    .ignoresSafeArea()
            }
        }
        .sheet(item: $linkedFileTarget) { target in
            NavigationStack {
                RemoteFileViewerView(store: store, deviceID: target.deviceID, filePath: target.filePath)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { self.linkedFileTarget = nil }
                        }
                    }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            VStack(spacing: 12) {
                Spacer()
                ProgressView().tint(Theme.accent)
                Text("Loading file…")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
            }

        case .failed(let message):
            VStack(spacing: 14) {
                Spacer()
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(Theme.danger)
                Text(message)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Button("Retry") {
                    triggerManualRefresh()
                }
                .buttonStyle(.borderedProminent)
                Spacer()
            }

        case .mediaStreaming:
            VStack(spacing: 16) {
                if let player = lifecycle.player {
                    VideoPlayer(player: player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black)
                }
                if let progress = downloadProgress {
                    downloadProgressCard(progress)
                        .padding(.horizontal, 16)
                }
                if let stat {
                    HStack(spacing: 12) {
                        Label(RemoteFilesView.formatBytes(stat.size), systemImage: "film")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text("Streaming on demand")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textTertiary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
            }

        case .imageLoaded:
            ZStack {
                Color.black.ignoresSafeArea()
                if let previewImage {
                    ScrollView([.horizontal, .vertical]) {
                        Image(uiImage: previewImage)
                            .resizable()
                            .scaledToFit()
                            .scaleEffect(effectiveImageScale)
                            .gesture(
                                MagnifyGesture()
                                    .onChanged { value in
                                        gestureImageScale = value.magnification
                                    }
                                    .onEnded { value in
                                        steadyImageScale = max(1.0, min(5.0, steadyImageScale * value.magnification))
                                        gestureImageScale = 1.0
                                    }
                            )
                            .onTapGesture(count: 2) {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    steadyImageScale = steadyImageScale > 1.05 ? 1.0 : 2.5
                                    gestureImageScale = 1.0
                                }
                            }
                            .contextMenu {
                                Button {
                                    copyPreviewImage(previewImage)
                                } label: {
                                    Label(String(localized: "Copy Image"), systemImage: "doc.on.doc")
                                }
                                if let result = downloadedResult {
                                    Button {
                                        sharingURL = result.fileURL
                                    } label: {
                                        Label(String(localized: "Save / Share"), systemImage: "square.and.arrow.up")
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }

        case .textLoaded:
            VStack(spacing: 0) {
                if supportsVisualDocumentToggle {
                    Picker(String(localized: "View mode"), selection: $showRichPreview) {
                        Text("Preview").tag(true)
                        Text("Source").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Theme.surface)
                    Rectangle().fill(Theme.border).frame(height: 1)
                }
                if textTruncated, let stat {
                    HStack(spacing: 10) {
                        Text("Showing first 512 KB of \(RemoteFilesView.formatBytes(stat.size))")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        if !isDownloading {
                            Button("Download Full File") {
                                startDiskDownload(stat: stat, autoShare: true)
                            }
                            .font(.system(size: 12, weight: .semibold))
                            .tint(Theme.accent)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Theme.surface)
                }
                if let progress = downloadProgress {
                    downloadProgressCard(progress)
                        .padding(12)
                }
                if isHTMLOrSVGFile && showRichPreview {
                    SandboxedHTMLPreviewWebView(
                        content: textPreview ?? "",
                        isSVG: fileExtension == "svg"
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if isMarkdownFile && showRichPreview {
                    ScrollView {
                        RichMarkdownView(
                            markdown: textPreview ?? "",
                            workingDirectory: URL(fileURLWithPath: entry.path).deletingLastPathComponent().path,
                            fontSize: 14,
                            autoExpandTableDetails: false,
                            onOpenFile: { path in
                                linkedFileTarget = RemoteFilePreviewSheetTarget(
                                    deviceID: deviceID,
                                    filePath: path
                                )
                            }
                        )
                        .padding(16)
                    }
                    .refreshable {
                        await prepare(isManualRefresh: true)
                    }
                } else {
                    ScrollView([.vertical, .horizontal]) {
                        Text(textPreview ?? "")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Theme.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                    .refreshable {
                        await prepare(isManualRefresh: true)
                    }
                }
            }

        case .readyToDownload:
            VStack(spacing: 20) {
                Spacer()
                IconTile(
                    systemName: entry.kind.symbolName,
                    size: 64,
                    cornerRadius: 18,
                    color: entry.kind.accentColor,
                    fill: Theme.surface
                )
                VStack(spacing: 6) {
                    Text(entry.name)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .multilineTextAlignment(.center)
                    if let stat {
                        Text(RemoteFilesView.formatBytes(stat.size))
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.textSecondary)
                        if stat.compressible {
                            Label("Compressed transfer enabled (>100 MB)", systemImage: "arrow.down.right.and.arrow.up.left")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Theme.accent)
                                .padding(.top, 2)
                        }
                    }
                }
                .padding(.horizontal, 24)

                if let progress = downloadProgress {
                    downloadProgressCard(progress)
                        .padding(.horizontal, 24)
                } else if let result = downloadedResult {
                    VStack(spacing: 12) {
                        if let savings = compressionSavings(result) {
                            Label("Saved \(savings)% via compressed transfer", systemImage: "checkmark.seal.fill")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Theme.success)
                        }
                        HStack(spacing: 12) {
                            Button {
                                quickLookURL = result.fileURL
                            } label: {
                                Label("Preview", systemImage: "eye")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            Button {
                                sharingURL = result.fileURL
                            } label: {
                                Label("Save / Share", systemImage: "square.and.arrow.up")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.horizontal, 24)
                    }
                } else if let stat {
                    Button {
                        startDiskDownload(stat: stat, autoShare: false)
                    } label: {
                        Label("Download to Phone", systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .padding(.horizontal, 24)
                }
                Spacer()
            }
        }
    }

    private func downloadProgressCard(_ progress: RemoteFileTransferProgress) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(RemoteFilesView.formatBytes(progress.bytesReceived)) / \(RemoteFilesView.formatBytes(progress.totalBytes))")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Text("\(Int(progress.fractionCompleted * 100))%")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundStyle(Theme.accent)
            }
            ProgressView(value: progress.fractionCompleted)
                .tint(Theme.accent)
            HStack(spacing: 8) {
                if !progress.transport.isEmpty {
                    MobileE2EEBadge(
                        mode: MobileE2EEConnectionMode(rawTransport: progress.transport),
                        fingerprint: deviceE2EEFingerprint,
                        style: .compact,
                        showP2PTag: false
                    )
                }
                if let saved = progress.compressionSavingsPercent {
                    Label("Compressed · Saved \(saved)%", systemImage: "bolt.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.success)
                } else if !progress.transport.isEmpty {
                    Text(progress.transport == "p2p" ? "Direct P2P" : "Server Relay")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Button("Cancel", role: .destructive) {
                    lifecycle.downloadTask?.cancel()
                    lifecycle.downloadTask = nil
                    isDownloading = false
                    downloadProgress = nil
                }
                .font(.system(size: 12, weight: .semibold))
            }
        }
        .padding(14)
        .card(cornerRadius: 14)
    }

    private func compressionSavings(_ result: RemoteFileDownloadResult) -> Int? {
        guard result.usedCompression, result.totalBytes > 0, result.wireBytes < result.totalBytes else {
            return nil
        }
        let pct = Int((Double(result.totalBytes - result.wireBytes) / Double(result.totalBytes) * 100.0).rounded())
        return pct > 0 ? pct : nil
    }

    private func copyPreviewImage(_ image: UIImage) {
        UIPasteboard.general.image = image
        MobileHaptics.success()
        copiedImageFeedback = true
        copiedImageResetTask?.cancel()
        copiedImageResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1350))
            guard !Task.isCancelled else { return }
            copiedImageFeedback = false
        }
    }

    private func triggerManualRefresh() {
        guard !isRefreshing else { return }
        MobileHaptics.light()
        isManualRefreshPending = true
        prepareToken += 1
    }

    private func prepare(isManualRefresh: Bool = false) async {
        let tokenForRun = prepareToken
        let preserveExisting = RemoteFileViewerReloadPolicy.shouldPreserveExistingContentDuringRefresh(
            phase: phase.kind,
            isManualRefresh: isManualRefresh
        )
        let accountID = store.activeAccountID ?? "default"

        if isManualRefresh {
            isRefreshing = true
            // Drop stale file transfer socket and any cached image entry so manual
            // refresh always fetches fresh metadata & bytes from the remote host.
            if transferClient.connected {
                transferClient.disconnectForBackground()
            }
            if entry.kind == .image || stat?.kind == .image {
                MobileImagePipeline.shared.invalidateImage(
                    accountID: accountID,
                    deviceID: deviceID,
                    path: entry.path
                )
            }
        }

        if !preserveExisting {
            // Show cached image immediately on initial load while revalidating metadata.
            if !isManualRefresh,
               entry.kind == .image,
               let mem = MobileImagePipeline.shared.cachedMemoryImage(
                accountID: accountID,
                deviceID: deviceID,
                path: entry.path
               ) {
                previewImage = mem.image
                phase = .imageLoaded
            } else {
                phase = .loading
            }
        }

        defer {
            if isManualRefresh {
                isRefreshing = false
            }
        }

        guard let api = store.api else {
            loadedPrepareToken = tokenForRun
            let message = String(localized: "Unable to connect. Check your connection and try again.")
            if preserveExisting {
                actionError = message
                MobileHaptics.error()
            } else if previewImage == nil {
                phase = .failed(message)
            }
            return
        }
        actionError = nil
        transferClient.onUnauthorized = { [weak store] code in
            guard let store, let accountID = store.activeAccountID else { return }
            store.handleUnauthorized(accountID: accountID, code: code)
        }

        do {
            let fileStat = try await api.fileStat(deviceID: deviceID, path: entry.path)
            guard !Task.isCancelled else { return }
            let statChanged = stat.map { $0.size != fileStat.size || $0.mtime != fileStat.mtime } ?? false
            if isManualRefresh && statChanged, let previous = downloadedResult?.fileURL {
                try? FileManager.default.removeItem(at: previous.deletingLastPathComponent())
                downloadedResult = nil
                lifecycle.tempFileURL = nil
            }
            stat = fileStat
            guard !fileStat.is_dir else {
                loadedPrepareToken = tokenForRun
                let message = RemoteAPIError(code: "is_directory", status: 409).localizedDescription
                if preserveExisting {
                    actionError = message
                    MobileHaptics.error()
                } else {
                    phase = .failed(message)
                }
                return
            }
            guard fileStat.transferable, fileStat.size <= RemoteFileLimits.maxFileBytes else {
                loadedPrepareToken = tokenForRun
                let message = RemoteAPIError(code: "file_too_large", status: 413).localizedDescription
                if preserveExisting {
                    actionError = message
                    MobileHaptics.error()
                } else {
                    phase = .failed(message)
                }
                return
            }

            let kind = fileStat.kind
            if (kind == .video || kind == .audio) && RemoteFileKind.supportsNativeAVPlayer(name: fileStat.name) {
                let previousTime = isManualRefresh ? lifecycle.player?.currentTime() : nil
                let wasPlaying = isManualRefresh && (lifecycle.player?.rate ?? 0) > 0
                try await transferClient.ensureConnected(api: api, deviceID: deviceID, mode: store.mode)
                guard !Task.isCancelled else { return }
                lifecycle.mediaLoader?.stop()
                let loader = RemoteMediaResourceLoader(
                    stat: fileStat,
                    api: api,
                    deviceID: deviceID,
                    client: transferClient,
                    modeProvider: { [weak store] in store?.mode ?? "auto" }
                )
                loader.onError = { error in
                    actionError = error.localizedDescription
                }
                lifecycle.mediaLoader = loader
                let item = AVPlayerItem(asset: loader.makeAsset())
                let avPlayer = AVPlayer(playerItem: item)
                lifecycle.player = avPlayer
                phase = .mediaStreaming
                loadedPrepareToken = tokenForRun
                if let previousTime, previousTime.isValid, previousTime.seconds > 0 {
                    await avPlayer.seek(to: previousTime)
                }
                if !isManualRefresh || wasPlaying {
                    avPlayer.play()
                }
                if isManualRefresh { MobileHaptics.success() }
                return
            }

            if kind == .text {
                let previewLen = Int(min(UInt64(RemoteFileLimits.inlineTextPreviewMaxBytes), fileStat.size))
                var buffer = Data()
                buffer.reserveCapacity(previewLen)
                var offset: UInt64 = 0
                while offset < UInt64(previewLen) {
                    let step = Int(min(UInt64(RemoteFileLimits.relayChunkBytes), UInt64(previewLen) - offset))
                    let chunk = try await transferClient.readChunk(
                        api: api,
                        deviceID: deviceID,
                        mode: store.mode,
                        path: fileStat.path,
                        offset: offset,
                        length: step,
                        compress: true
                    )
                    buffer.append(chunk.rawData)
                    if chunk.rawData.isEmpty || chunk.eof { break }
                    offset += UInt64(chunk.rawData.count)
                }
                guard !Task.isCancelled else { return }
                textPreview = String(data: buffer, encoding: .utf8)
                    ?? String(decoding: buffer, as: UTF8.self)
                textTruncated = fileStat.size > UInt64(previewLen)
                phase = .textLoaded
                loadedPrepareToken = tokenForRun
                if isManualRefresh { MobileHaptics.success() }
                return
            }

            if kind == .image && fileStat.size <= RemoteFileLimits.inlineImagePreviewMaxBytes {
                await loadCachedImagePreview(stat: fileStat, preserveExistingOnError: preserveExisting)
                loadedPrepareToken = tokenForRun
                if isManualRefresh && actionError == nil { MobileHaptics.success() }
                return
            }

            phase = .readyToDownload
            loadedPrepareToken = tokenForRun
            if isManualRefresh { MobileHaptics.success() }
        } catch is CancellationError where Task.isCancelled {
            return
        } catch {
            if let apiError = error as? RemoteAPIError, apiError.unauthorized {
                store.handle(error)
                return
            }
            loadedPrepareToken = tokenForRun
            if preserveExisting {
                actionError = error.localizedDescription
                MobileHaptics.error()
            } else if previewImage == nil {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func handleForegroundResume() {
        // Tear down any potentially half-open private file transfer socket left over
        // from background suspension without automatically reloading the active preview.
        if transferClient.connected {
            transferClient.disconnectForBackground()
        }
        if RemoteFileViewerReloadPolicy.shouldAutoReloadOnForegroundResume(phase: phase.kind) {
            prepareToken += 1
        }
    }

    private func loadCachedImagePreview(
        stat: RemoteFileStat,
        preserveExistingOnError: Bool = false
    ) async {
        actionError = nil
        if previewImage == nil {
            phase = .readyToDownload
            isDownloading = true
            downloadProgress = RemoteFileTransferProgress(
                bytesReceived: 0,
                totalBytes: stat.size,
                wireBytesReceived: 0,
                usedCompression: false,
                transport: ""
            )
        }
        defer {
            isDownloading = false
            downloadProgress = nil
        }
        do {
            let loaded = try await MobileImagePipeline.shared.loadRemoteImage(
                store: store,
                deviceID: deviceID,
                path: stat.path,
                knownStat: stat,
                maxPixelSize: MobileImagePipeline.fullDisplayMaxPixelSize,
                priority: .high,
                onProgress: { progress in
                    if previewImage == nil {
                        downloadProgress = progress
                    }
                }
            )
            guard !Task.isCancelled else { return }
            previewImage = loaded.image
            phase = .imageLoaded
        } catch is CancellationError where Task.isCancelled {
            return
        } catch {
            if let apiError = error as? RemoteAPIError, apiError.unauthorized {
                store.handle(error)
                return
            }
            if preserveExistingOnError || previewImage != nil {
                actionError = error.localizedDescription
                MobileHaptics.error()
            } else {
                actionError = error.localizedDescription
                phase = .readyToDownload
                MobileHaptics.error()
            }
        }
    }

    private func shareCachedImageIfAvailable(stat: RemoteFileStat) -> Bool {
        let accountID = store.activeAccountID ?? "default"
        guard let data = MobileImagePipeline.shared.cachedOriginalData(
            accountID: accountID,
            deviceID: deviceID,
            path: stat.path
        ) else {
            return false
        }
        let tempURL = RemoteFileTempStorage.makeTemporaryFileURL(
            accountID: store.activeAccountID,
            filename: stat.name
        )
        do {
            try data.write(to: tempURL, options: .atomic)
            if let previous = downloadedResult?.fileURL {
                try? FileManager.default.removeItem(at: previous.deletingLastPathComponent())
            }
            let result = RemoteFileDownloadResult(
                fileURL: tempURL,
                totalBytes: UInt64(data.count),
                wireBytes: 0,
                usedCompression: false,
                transport: ""
            )
            downloadedResult = result
            lifecycle.tempFileURL = tempURL
            sharingURL = tempURL
            MobileHaptics.success()
            return true
        } catch {
            return false
        }
    }

    private func startDiskDownload(stat: RemoteFileStat, autoShare: Bool, previewAsImage: Bool = false) {
        guard let api = store.api, !isDownloading else { return }
        actionError = nil
        isDownloading = true
        downloadProgress = RemoteFileTransferProgress(
            bytesReceived: 0,
            totalBytes: stat.size,
            wireBytesReceived: 0,
            usedCompression: false,
            transport: transferClient.transport
        )
        lifecycle.downloadTask = Task {
            defer {
                lifecycle.downloadTask = nil
                isDownloading = false
            }
            do {
                let result = try await transferClient.downloadToDisk(
                    api: api,
                    deviceID: deviceID,
                    mode: store.mode,
                    accountID: store.activeAccountID,
                    stat: stat,
                    onProgress: { progress in
                        downloadProgress = progress
                    }
                )
                downloadProgress = nil
                if let previous = downloadedResult?.fileURL {
                    try? FileManager.default.removeItem(at: previous.deletingLastPathComponent())
                }
                downloadedResult = result
                lifecycle.tempFileURL = result.fileURL
                MobileHaptics.success()
                if previewAsImage {
                    if let data = try? Data(contentsOf: result.fileURL),
                       let image = UIImage(data: data) {
                        previewImage = image
                        phase = .imageLoaded
                    } else {
                        phase = .readyToDownload
                    }
                } else if autoShare {
                    sharingURL = result.fileURL
                }
            } catch is CancellationError {
                downloadProgress = nil
            } catch {
                downloadProgress = nil
                if let apiError = error as? RemoteAPIError, apiError.unauthorized {
                    store.handle(error)
                    return
                }
                actionError = error.localizedDescription
                MobileHaptics.error()
            }
        }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct QuickLookPreviewSheet: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
    }
}

private struct SandboxedHTMLPreviewWebView: UIViewRepresentable {
    let content: String
    let isSVG: Bool

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastLoadedHTML: String?

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            // Restore already-fetched HTML from memory if iOS reclaimed the
            // WebContent process in the background, avoiding a network re-fetch.
            if let html = lastLoadedHTML {
                webView.loadHTMLString(html, baseURL: nil)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = UIColor(Theme.bg)
        webView.scrollView.backgroundColor = webView.backgroundColor
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let html: String
        if isSVG {
            html = """
            <!doctype html>
            <html><head><meta name="viewport" content="width=device-width,initial-scale=1">
            <style>html,body{margin:0;padding:16px;background:#101216;display:flex;justify-content:center;align-items:center;min-height:100vh;}svg{max-width:100%;height:auto;}</style>
            </head><body>\(content)</body></html>
            """
        } else {
            html = content
        }
        guard context.coordinator.lastLoadedHTML != html else { return }
        context.coordinator.lastLoadedHTML = html
        webView.loadHTMLString(html, baseURL: nil)
    }
}
