import AppKit
import SwiftUI

// MARK: - Conflict File List Item

struct GitConflictFileEntry: Identifiable, Equatable, Sendable {
    let id: String
    let repoRelativePath: String
    let displayPath: String
    let fileName: String
    let porcelainStatus: String
    let kind: GitConflictKind
    var isResolved: Bool

    var parentDirectory: String? {
        let dir = (displayPath as NSString).deletingLastPathComponent
        return (!dir.isEmpty && dir != ".") ? dir : nil
    }
}

struct GitConflictResolverConfiguration {
    let projectName: String
    let worktreeRoot: String
    let branch: String?
    let operation: GitOperationState?
    let remoteEndpoint: RemoteWorkspaceEndpoint?
    let conflictFiles: [GitChangedFile]
    let initialFilePath: String?
    let onDidMutateRepo: (() -> Void)?
    let onContinueOperation: (() -> Void)?
}

// MARK: - ViewModel

@MainActor
final class GitConflictResolverViewModel: ObservableObject {
    @Published var projectName: String = ""
    @Published var worktreeRoot: String = ""
    @Published var branch: String?
    @Published var operation: GitOperationState?
    @Published var remoteEndpoint: RemoteWorkspaceEndpoint?

    @Published var files: [GitConflictFileEntry] = []
    @Published var selectedFileID: String?
    @Published var isSidebarVisible: Bool = true

    @Published var loadedContent: GitLoadedConflictContent?
    @Published var isLoading: Bool = false
    @Published var isApplying: Bool = false
    @Published var toastMessage: String?
    @Published var toastIsError: Bool = false

    let editorController = WincEditorController()

    var onDidMutateRepo: (() -> Void)?
    var onContinueOperation: (() -> Void)?

    private var loadTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    var selectedFile: GitConflictFileEntry? {
        guard let selectedFileID else { return nil }
        return files.first(where: { $0.id == selectedFileID })
    }

    var remainingFileCount: Int {
        files.count(where: { !$0.isResolved })
    }

    var allFilesResolved: Bool {
        !files.isEmpty && remainingFileCount == 0
    }

    var isShowingWincThreeWayMerge: Bool {
        if case .textThreeWay = loadedContent, let file = selectedFile, !file.isResolved {
            return true
        }
        return false
    }

    var hasUnsavedEditsInSelectedFile: Bool {
        guard isShowingWincThreeWayMerge else { return false }
        return editorController.mergeSnapshot.hasUnsavedChanges
    }

    func configure(_ config: GitConflictResolverConfiguration) {
        self.projectName = config.projectName
        self.worktreeRoot = config.worktreeRoot
        self.branch = config.branch
        self.operation = config.operation
        self.remoteEndpoint = config.remoteEndpoint
        self.onDidMutateRepo = config.onDidMutateRepo
        self.onContinueOperation = config.onContinueOperation

        let mapped = config.conflictFiles.map { file in
            GitConflictFileEntry(
                id: file.repoRelativePath,
                repoRelativePath: file.repoRelativePath,
                displayPath: file.path,
                fileName: file.fileName,
                porcelainStatus: file.status,
                kind: GitConflictKind(porcelainStatus: file.status),
                isResolved: false
            )
        }
        self.files = mapped
        self.isSidebarVisible = mapped.count > 1 || config.initialFilePath == nil

        let initialID: String?
        if let initialFilePath = config.initialFilePath,
           let match = mapped.first(where: { $0.repoRelativePath == initialFilePath }) {
            initialID = match.id
        } else {
            initialID = mapped.first?.id
        }

        selectFile(id: initialID, promptIfDirty: false)
    }

    func releaseLoadedDocuments() {
        loadTask?.cancel()
        loadTask = nil
        toastTask?.cancel()
        toastTask = nil
        loadedContent = nil
        isLoading = false
        isApplying = false
        // Reset Winc buffer so memory is released immediately when window closes.
        _ = editorController.openMerge(
            baseBytes: nil,
            oursBytes: nil,
            theirsBytes: nil,
            displayName: "",
            leftTitle: "",
            centerTitle: "",
            rightTitle: "",
            autoApplyNonConflicting: true
        )
    }

    func selectFile(id: String?, promptIfDirty: Bool = true) {
        if promptIfDirty && id != selectedFileID && hasUnsavedEditsInSelectedFile {
            guard confirmDiscardUnsavedEdits() else { return }
        }

        selectedFileID = id
        loadTask?.cancel()
        loadedContent = nil

        guard let file = selectedFile else {
            isLoading = false
            return
        }
        if file.isResolved {
            isLoading = false
            return
        }

        isLoading = true
        let root = worktreeRoot
        let relPath = file.repoRelativePath
        let displayPath = file.displayPath
        let status = file.porcelainStatus
        let branchName = branch
        let op = operation
        let remote = remoteEndpoint
        let targetID = file.id

        loadTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) {
                GitConflictResolverService.loadConflict(
                    worktreeRoot: root,
                    repoRelativePath: relPath,
                    porcelainStatus: status,
                    branch: branchName,
                    operation: op,
                    remoteEndpoint: remote
                )
            }.value
            guard let self, !Task.isCancelled, self.selectedFileID == targetID else { return }
            self.isLoading = false
            self.loadedContent = loaded
            if case .textThreeWay(let baseBytes, let oursBytes, let theirsBytes, let labels, _) = loaded {
                let leftHeader = Self.paneHeader(title: labels.leftTitle, subtitle: labels.leftSubtitle)
                let rightHeader = Self.paneHeader(title: labels.rightTitle, subtitle: labels.rightSubtitle)
                self.editorController.openMerge(
                    baseBytes: baseBytes,
                    oursBytes: oursBytes,
                    theirsBytes: theirsBytes,
                    displayName: displayPath,
                    leftTitle: leftHeader,
                    centerTitle: labels.centerTitle,
                    rightTitle: rightHeader,
                    autoApplyNonConflicting: true
                )
            }
        }
    }

    private static func paneHeader(title: String, subtitle: String?) -> String {
        if let subtitle, !subtitle.isEmpty {
            return "\(title) · \(subtitle)"
        }
        return title
    }

    // MARK: - Winc 3-Way Merge Actions

    func navigateConflict(step: Int) {
        let action: WincMergeAction = step >= 0 ? WINC_MERGE_NEXT_CONFLICT : WINC_MERGE_PREV_CONFLICT
        editorController.runMergeAction(action)
    }

    func acceptLeftForFocusedConflict() {
        editorController.runMergeAction(WINC_MERGE_ACCEPT_LEFT_FOCUSED)
    }

    func acceptRightForFocusedConflict() {
        editorController.runMergeAction(WINC_MERGE_ACCEPT_RIGHT_FOCUSED)
    }

    func acceptBothForFocusedConflict() {
        editorController.runMergeAction(WINC_MERGE_ACCEPT_BOTH_FOCUSED)
    }

    func applyAllNonConflictingChanges() {
        let before = editorController.mergeSnapshot.unappliedNonConflicting
        if editorController.runMergeAction(WINC_MERGE_APPLY_NON_CONFLICTING) {
            flashToast(String(format: String(localized: "Applied %lld non-conflicting changes"), max(before, 1)))
        } else {
            flashToast(String(localized: "No pending non-conflicting changes"))
        }
    }

    func resolveAllRemainingConflicts(preferLeft: Bool) {
        let before = editorController.mergeSnapshot.unresolvedConflicts
        let action: WincMergeAction = preferLeft ? WINC_MERGE_RESOLVE_ALL_LEFT : WINC_MERGE_RESOLVE_ALL_RIGHT
        if editorController.runMergeAction(action) {
            let msg = preferLeft
                ? String(format: String(localized: "Accepted left for %lld conflicts"), max(before, 1))
                : String(format: String(localized: "Accepted right for %lld conflicts"), max(before, 1))
            flashToast(msg)
        }
    }

    func resetDocument(autoApplyNonConflicting: Bool) {
        let action: WincMergeAction = autoApplyNonConflicting
            ? WINC_MERGE_RESET_AUTO_APPLY
            : WINC_MERGE_RESET_TO_BASE
        editorController.runMergeAction(action)
    }

    func undo() {
        editorController.runMergeAction(WINC_MERGE_UNDO)
    }

    func redo() {
        editorController.runMergeAction(WINC_MERGE_REDO)
    }

    // MARK: - Git Persistence Actions

    func applyCurrentMerge() {
        guard let file = selectedFile, !file.isResolved, isShowingWincThreeWayMerge, !isApplying else { return }
        let mSnap = editorController.mergeSnapshot

        if mSnap.unresolvedConflicts > 0 {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(
                format: String(localized: "%lld unresolved conflicts remain"),
                mSnap.unresolvedConflicts
            )
            alert.informativeText = String(
                localized: "Are you sure you want to apply and stage this file with unresolved conflicts?"
            )
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.addButton(withTitle: String(localized: "Apply Anyway"))
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        } else if mSnap.unappliedNonConflicting > 0 {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = String(
                format: String(localized: "%lld non-conflicting changes have not been applied"),
                mSnap.unappliedNonConflicting
            )
            alert.informativeText = String(
                localized: "Apply all remaining non-conflicting changes before saving?"
            )
            alert.addButton(withTitle: String(localized: "Apply Non-Conflicting & Save"))
            alert.addButton(withTitle: String(localized: "Save As Is"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            let response = alert.runModal()
            if response == .alertThirdButtonReturn { return }
            if response == .alertFirstButtonReturn {
                editorController.runMergeAction(WINC_MERGE_APPLY_NON_CONFLICTING)
            }
        }

        let mergedText = editorController.copyAllText(maxBytes: GitConflictResolverService.maxTextMergeBytes * 2) ?? ""
        let root = worktreeRoot
        let relPath = file.repoRelativePath
        let remote = remoteEndpoint
        isApplying = true

        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                GitConflictResolverService.applyMergedText(
                    mergedText,
                    worktreeRoot: root,
                    repoRelativePath: relPath,
                    remoteEndpoint: remote
                )
            }.value
            guard let self else { return }
            self.isApplying = false
            switch result {
            case .success:
                self.markEntryResolvedAndAdvance(
                    fileID: file.id,
                    message: String(format: String(localized: "Resolved %@"), file.fileName)
                )
            case .failure(let error):
                self.flashToast(error.message, isError: true)
            }
        }
    }

    func acceptOurs(file: GitConflictFileEntry) {
        guard !isApplying else { return }
        let root = worktreeRoot
        let remote = remoteEndpoint
        isApplying = true
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                GitConflictResolverService.acceptOurs(
                    worktreeRoot: root,
                    repoRelativePath: file.repoRelativePath,
                    porcelainStatus: file.porcelainStatus,
                    remoteEndpoint: remote
                )
            }.value
            guard let self else { return }
            self.isApplying = false
            switch result {
            case .success:
                self.markEntryResolvedAndAdvance(
                    fileID: file.id,
                    message: String(format: String(localized: "Accepted yours for %@"), file.fileName)
                )
            case .failure(let error):
                self.flashToast(error.message, isError: true)
            }
        }
    }

    func acceptTheirs(file: GitConflictFileEntry) {
        guard !isApplying else { return }
        let root = worktreeRoot
        let remote = remoteEndpoint
        isApplying = true
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                GitConflictResolverService.acceptTheirs(
                    worktreeRoot: root,
                    repoRelativePath: file.repoRelativePath,
                    porcelainStatus: file.porcelainStatus,
                    remoteEndpoint: remote
                )
            }.value
            guard let self else { return }
            self.isApplying = false
            switch result {
            case .success:
                self.markEntryResolvedAndAdvance(
                    fileID: file.id,
                    message: String(format: String(localized: "Accepted theirs for %@"), file.fileName)
                )
            case .failure(let error):
                self.flashToast(error.message, isError: true)
            }
        }
    }

    func deleteConflictedFile(_ file: GitConflictFileEntry) {
        guard !isApplying else { return }
        let root = worktreeRoot
        let remote = remoteEndpoint
        isApplying = true
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                GitConflictResolverService.deleteConflictedFile(
                    worktreeRoot: root,
                    repoRelativePath: file.repoRelativePath,
                    remoteEndpoint: remote
                )
            }.value
            guard let self else { return }
            self.isApplying = false
            switch result {
            case .success:
                self.markEntryResolvedAndAdvance(
                    fileID: file.id,
                    message: String(format: String(localized: "Removed %@"), file.fileName)
                )
            case .failure(let error):
                self.flashToast(error.message, isError: true)
            }
        }
    }

    func markWorkingTreeAsResolved(_ file: GitConflictFileEntry) {
        guard !isApplying else { return }
        let root = worktreeRoot
        let remote = remoteEndpoint
        isApplying = true
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                GitConflictResolverService.markAsResolved(
                    worktreeRoot: root,
                    repoRelativePath: file.repoRelativePath,
                    porcelainStatus: file.porcelainStatus,
                    remoteEndpoint: remote
                )
            }.value
            guard let self else { return }
            self.isApplying = false
            switch result {
            case .success:
                self.markEntryResolvedAndAdvance(
                    fileID: file.id,
                    message: String(format: String(localized: "Marked %@ as resolved"), file.fileName)
                )
            case .failure(let error):
                self.flashToast(error.message, isError: true)
            }
        }
    }

    func confirmDiscardUnsavedEdits() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Discard unsaved merge changes?")
        alert.informativeText = String(localized: "Your unapplied conflict resolutions in this file will be lost.")
        alert.addButton(withTitle: String(localized: "Discard"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func markEntryResolvedAndAdvance(fileID: String, message: String) {
        if let idx = files.firstIndex(where: { $0.id == fileID }) {
            files[idx].isResolved = true
        }
        onDidMutateRepo?()
        flashToast(message)

        if let nextUnresolved = files.first(where: { !$0.isResolved }) {
            selectFile(id: nextUnresolved.id, promptIfDirty: false)
        } else {
            loadedContent = nil
        }
    }

    func flashToast(_ message: String, isError: Bool = false) {
        toastTask?.cancel()
        toastMessage = message
        toastIsError = isError
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(isError ? 4.5 : 2.5))
            guard let self, !Task.isCancelled else { return }
            self.toastMessage = nil
        }
    }
}

// MARK: - Window Controller

@MainActor
final class GitConflictResolverWindowController: NSWindowController, NSWindowDelegate {
    static let shared = GitConflictResolverWindowController()

    private let viewModel = GitConflictResolverViewModel()
    private var hasPositioned = false
    private var keyMonitor: Any?

    static let minimumWindowSize = NSSize(width: 980, height: 580)

    private init() {
        let window = EscapeClosableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1420, height: 860),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        window.identifier = .init(rawValue: "dev.adeck.mac.gitConflictResolver")
        window.title = String(localized: "Resolve Conflicts")
        window.minSize = Self.minimumWindowSize
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        IsolatedPreviewHost.applyChrome(to: window)

        let rootView = GitConflictResolverRootView(
            viewModel: viewModel,
            editorController: viewModel.editorController,
            onClose: { [weak self] in
                self?.attemptClose()
            }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    func present(
        section: ProjectChangesScan,
        initialFilePath: String? = nil,
        remoteEndpoint: RemoteWorkspaceEndpoint? = nil,
        onDidMutateRepo: (() -> Void)? = nil,
        onContinueOperation: (() -> Void)? = nil,
        over anchor: NSWindow? = nil
    ) {
        if EmbeddedToolTabManager.shared.openGitConflictResolver(
            EmbeddedGitConflictPayload(
                section: section,
                initialFilePath: initialFilePath,
                remoteEndpoint: remoteEndpoint,
                onDidMutateRepo: onDidMutateRepo,
                onContinueOperation: onContinueOperation
            ),
            over: anchor
        ) {
            return
        }
        presentInFloatingWindow(
            section: section,
            initialFilePath: initialFilePath,
            remoteEndpoint: remoteEndpoint,
            onDidMutateRepo: onDidMutateRepo,
            onContinueOperation: onContinueOperation,
            over: anchor
        )
    }

    func presentInFloatingWindow(
        section: ProjectChangesScan,
        initialFilePath: String? = nil,
        remoteEndpoint: RemoteWorkspaceEndpoint? = nil,
        onDidMutateRepo: (() -> Void)? = nil,
        onContinueOperation: (() -> Void)? = nil,
        over anchor: NSWindow? = nil
    ) {
        guard let window, let root = section.worktreeRoot else { return }
        let conflictFiles = section.files.filter(\.isConflict)
        guard !conflictFiles.isEmpty else { return }

        IsolatedPreviewHost.applyChrome(to: window)
        viewModel.configure(GitConflictResolverConfiguration(
            projectName: section.project.name,
            worktreeRoot: root,
            branch: section.branch,
            operation: section.operation,
            remoteEndpoint: remoteEndpoint,
            conflictFiles: conflictFiles,
            initialFilePath: initialFilePath,
            onDidMutateRepo: onDidMutateRepo,
            onContinueOperation: onContinueOperation
        ))

        installKeyMonitorIfNeeded()
        NSApp.activate(ignoringOtherApps: true)
        positionIfNeeded(window, over: anchor)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }

    private func attemptClose() {
        window?.performClose(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if viewModel.hasUnsavedEditsInSelectedFile {
            return viewModel.confirmDiscardUnsavedEdits()
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        viewModel.releaseLoadedDocuments()
    }

    private func installKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, window.isKeyWindow else {
                return event
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard let chars = event.charactersIgnoringModifiers?.lowercased() else {
                return event
            }

            if flags == .command && chars == "[" {
                self.viewModel.navigateConflict(step: -1)
                return nil
            }
            if flags == .command && chars == "]" {
                self.viewModel.navigateConflict(step: 1)
                return nil
            }
            if flags == .command && chars == "s" {
                self.viewModel.applyCurrentMerge()
                return nil
            }
            return event
        }
    }

    private func positionIfNeeded(_ window: NSWindow, over anchor: NSWindow?) {
        guard !hasPositioned else { return }
        hasPositioned = true
        let screen = anchor?.screen ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            let width = min(max(1320, visible.width * 0.90), visible.width - 36)
            let height = min(max(780, visible.height * 0.86), visible.height - 36)
            let x = visible.midX - width / 2
            let y = visible.midY - height / 2
            window.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        } else {
            window.center()
        }
    }
}

// MARK: - Root SwiftUI Layout (Matches DiffReviewWindow + WincEditorView)

struct GitConflictResolverRootView: View {
    @ObservedObject var viewModel: GitConflictResolverViewModel
    @ObservedObject var editorController: WincEditorController
    let onClose: () -> Void
    var isEmbeddedInTab: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared

    private var palette: WincGitPalette {
        WincGitPalette.forScheme(colorScheme)
    }

    var body: some View {
        VStack(spacing: 0) {
            topTitleToolbar
            Rectangle().fill(palette.border).frame(height: 1)

            if viewModel.isShowingWincThreeWayMerge {
                mergeActionToolbar
                Rectangle().fill(palette.border).frame(height: 1)
            }

            HStack(spacing: 0) {
                if viewModel.isSidebarVisible {
                    conflictFilesSidebar
                    Rectangle().fill(palette.border).frame(width: 1)
                }

                mainWorkspace
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(palette.sidebarBg)
        .overlay(alignment: .bottom) {
            if let message = viewModel.toastMessage {
                toastBanner(message: message, isError: viewModel.toastIsError)
                    .padding(.bottom, 34)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.18), value: viewModel.toastMessage)
    }

    // MARK: Top Title Bar (Window Chrome Header)

    private var topTitleToolbar: some View {
        HStack(spacing: 10) {
            if !isEmbeddedInTab {
                Spacer().frame(width: 68)
            }

            Button {
                viewModel.isSidebarVisible.toggle()
            } label: {
                Image(systemName: "sidebar.leading")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(viewModel.isSidebarVisible ? palette.accent : palette.textMuted)
                    .frame(width: 26, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(viewModel.isSidebarVisible ? palette.selectedBg : palette.hoverBg)
                    )
            }
            .buttonStyle(.plain)
            .help(String(localized: "Toggle Conflicted Files List"))

            Image(systemName: "arrow.triangle.merge")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(palette.gitConflict)

            Text(String(localized: "Resolve Conflicts"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.text)

            if !viewModel.projectName.isEmpty {
                Text("·")
                    .foregroundStyle(palette.textDim)
                Text(viewModel.projectName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
            }

            if let op = viewModel.operation {
                Text(op.label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.gitConflict)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule().fill(palette.gitConflict.opacity(palette.isDark ? 0.16 : 0.12))
                    )
            }

            Spacer(minLength: 12)

            if viewModel.allFilesResolved {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(palette.gitAdded)
                    Text(String(localized: "All conflicts resolved"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.gitAdded)
                }
            } else {
                Text(String(
                    format: String(localized: "%lld of %lld files remaining"),
                    viewModel.remainingFileCount,
                    viewModel.files.count
                ))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.textMuted)
            }

            if viewModel.isShowingWincThreeWayMerge {
                Button {
                    viewModel.applyCurrentMerge()
                } label: {
                    HStack(spacing: 5) {
                        if viewModel.isApplying {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .bold))
                        }
                        Text(String(localized: "Apply & Stage"))
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(palette.accentFill)
                    )
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isApplying)
                .help(String(localized: "Save merge result and stage file (⌘S)"))
            } else if viewModel.allFilesResolved {
                if let op = viewModel.operation, let onContinue = viewModel.onContinueOperation {
                    Button {
                        onContinue()
                        onClose()
                    } label: {
                        Text(op.continueButtonTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(palette.accentFill)
                            )
                    }
                    .buttonStyle(.plain)
                }
                Button(String(localized: "Done")) {
                    onClose()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(palette.headerBg)
    }

    // MARK: IntelliJ-style Merge Action Toolbar

    @ViewBuilder
    private var mergeActionToolbar: some View {
        if let file = viewModel.selectedFile {
            let mSnap = editorController.mergeSnapshot
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    WincFileTypeIcon(fileName: file.fileName, isDark: palette.isDark)
                    Text(file.displayPath)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: 320, alignment: .leading)

                toolbarDivider

                HStack(spacing: 4) {
                    toolbarIconButton(
                        systemName: "chevron.up",
                        help: String(localized: "Previous Conflict (⌘[)"),
                        disabled: mSnap.totalConflicts == 0
                    ) {
                        viewModel.navigateConflict(step: -1)
                    }
                    toolbarIconButton(
                        systemName: "chevron.down",
                        help: String(localized: "Next Conflict (⌘])"),
                        disabled: mSnap.totalConflicts == 0
                    ) {
                        viewModel.navigateConflict(step: 1)
                    }

                    if mSnap.unresolvedConflicts > 0 {
                        Text(String(
                            format: String(localized: "%lld conflicts remaining"),
                            mSnap.unresolvedConflicts
                        ))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.gitDeleted)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(
                            Capsule().fill(palette.gitDeleted.opacity(palette.isDark ? 0.16 : 0.12))
                        )
                    } else {
                        Text(String(localized: "No remaining conflicts"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.gitAdded)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(
                                Capsule().fill(palette.gitAdded.opacity(palette.isDark ? 0.16 : 0.12))
                            )
                    }
                }

                toolbarDivider

                if mSnap.focusedConflictUnresolved {
                    HStack(spacing: 4) {
                        toolbarPillButton(
                            title: String(localized: "Accept Left"),
                            systemName: "arrow.right.to.line"
                        ) {
                            viewModel.acceptLeftForFocusedConflict()
                        }
                        toolbarPillButton(
                            title: String(localized: "Accept Right"),
                            systemName: "arrow.left.to.line"
                        ) {
                            viewModel.acceptRightForFocusedConflict()
                        }
                        toolbarPillButton(
                            title: String(localized: "Accept Both"),
                            systemName: "arrow.left.and.right"
                        ) {
                            viewModel.acceptBothForFocusedConflict()
                        }
                    }

                    toolbarDivider
                }

                Button {
                    viewModel.applyAllNonConflictingChanges()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 10.5))
                        Text(String(localized: "Apply Non-Conflicting"))
                            .font(.system(size: 11, weight: .medium))
                        if mSnap.unappliedNonConflicting > 0 {
                            Text("\(mSnap.unappliedNonConflicting)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(Capsule().fill(palette.accent.opacity(0.22)))
                        }
                    }
                    .foregroundStyle(mSnap.unappliedNonConflicting > 0 ? palette.accent : palette.textMuted)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(palette.hoverBg)
                    )
                }
                .buttonStyle(.plain)
                .disabled(mSnap.unappliedNonConflicting == 0)
                .help(String(localized: "Apply all non-conflicting changes from both sides"))

                Spacer(minLength: 4)

                HStack(spacing: 3) {
                    toolbarIconButton(
                        systemName: "arrow.uturn.backward",
                        help: String(localized: "Undo (⌘Z)"),
                        disabled: !mSnap.canUndo
                    ) {
                        viewModel.undo()
                    }
                    toolbarIconButton(
                        systemName: "arrow.uturn.forward",
                        help: String(localized: "Redo (⌘⇧Z)"),
                        disabled: !mSnap.canRedo
                    ) {
                        viewModel.redo()
                    }
                }

                Menu {
                    Button(String(localized: "Accept All Left for Remaining Conflicts")) {
                        viewModel.resolveAllRemainingConflicts(preferLeft: true)
                    }
                    .disabled(mSnap.unresolvedConflicts == 0)

                    Button(String(localized: "Accept All Right for Remaining Conflicts")) {
                        viewModel.resolveAllRemainingConflicts(preferLeft: false)
                    }
                    .disabled(mSnap.unresolvedConflicts == 0)

                    Divider()

                    Button(String(localized: "Accept Entire File: Yours")) {
                        viewModel.acceptOurs(file: file)
                    }
                    Button(String(localized: "Accept Entire File: Theirs")) {
                        viewModel.acceptTheirs(file: file)
                    }

                    Divider()

                    Button(String(localized: "Reset to Base (Keep Non-Conflicting Pending)")) {
                        viewModel.resetDocument(autoApplyNonConflicting: false)
                    }
                    Button(String(localized: "Reset Merge Result")) {
                        viewModel.resetDocument(autoApplyNonConflicting: true)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.textMuted)
                        .frame(width: 24, height: 24)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(String(localized: "More Merge Actions"))
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(palette.headerBg.opacity(0.85))
        }
    }

    private var toolbarDivider: some View {
        Rectangle()
            .fill(palette.border)
            .frame(width: 1, height: 16)
    }

    private func toolbarIconButton(
        systemName: String,
        help: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(disabled ? palette.textDim : palette.text)
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .fill(palette.hoverBg)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }

    private func toolbarPillButton(
        title: String,
        systemName: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemName)
                    .font(.system(size: 10))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(palette.text)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(palette.hoverBg)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: Left Conflicted Files List

    private var conflictFilesSidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text(String(localized: "Conflicted Files"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textMuted)
                Spacer()
                Text("\(viewModel.files.count)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textDim)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(palette.headerBg)

            Rectangle().fill(palette.border).frame(height: 1)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(viewModel.files) { file in
                        conflictSidebarRow(file)
                    }
                }
                .padding(6)
            }
        }
        .frame(width: 256)
        .background(palette.sidebarBg)
    }

    private func conflictSidebarRow(_ file: GitConflictFileEntry) -> some View {
        let isSelected = viewModel.selectedFileID == file.id
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if file.isResolved {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.gitAdded)
                } else {
                    WincFileTypeIcon(fileName: file.fileName, isDark: palette.isDark)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(file.fileName)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(file.isResolved ? palette.textMuted : palette.text)
                        .strikethrough(file.isResolved, color: palette.textDim)
                        .lineLimit(1)

                    if let dir = file.parentDirectory {
                        Text(dir)
                            .font(.system(size: 10))
                            .foregroundStyle(palette.textDim)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(file.isResolved ? String(localized: "Resolved") : file.kind.shortLabel)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(file.isResolved ? palette.gitAdded : palette.gitConflict)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .fill((file.isResolved ? palette.gitAdded : palette.gitConflict).opacity(0.14))
                    )
            }

            if !file.isResolved && isSelected {
                HStack(spacing: 5) {
                    Button(String(localized: "Accept Yours")) {
                        viewModel.acceptOurs(file: file)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.text)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(palette.hoverBg))

                    Button(String(localized: "Accept Theirs")) {
                        viewModel.acceptTheirs(file: file)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.text)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(palette.hoverBg))

                    Spacer()
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? palette.selectedBg : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            viewModel.selectFile(id: file.id)
        }
        .contextMenu {
            if !file.isResolved {
                Button(String(localized: "Accept Yours")) {
                    viewModel.acceptOurs(file: file)
                }
                Button(String(localized: "Accept Theirs")) {
                    viewModel.acceptTheirs(file: file)
                }
                Divider()
                Button(String(localized: "Mark as Resolved")) {
                    viewModel.markWorkingTreeAsResolved(file)
                }
            }
        }
    }

    // MARK: Main Workspace (Native Winc 3-Way Merge Viewport)

    @ViewBuilder
    private var mainWorkspace: some View {
        if viewModel.allFilesResolved {
            allResolvedEmptyState
        } else if viewModel.isLoading {
            VStack(spacing: 10) {
                ProgressView()
                Text(String(localized: "Loading three-way conflict…"))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textMuted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let file = viewModel.selectedFile, file.isResolved {
            VStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(palette.gitAdded)
                Text(String(format: String(localized: "%@ is resolved"), file.fileName))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.text)
                if let next = viewModel.files.first(where: { !$0.isResolved }) {
                    Button(String(format: String(localized: "Open Next Conflict (%@)"), next.fileName)) {
                        viewModel.selectFile(id: next.id)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.isShowingWincThreeWayMerge {
            VStack(spacing: 0) {
                WincEditorView(controller: editorController)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                wincStatusBar
            }
        } else if let file = viewModel.selectedFile,
                  case .deleteConflict(let kind, let labels, let oursPreview, let theirsPreview, let isBinary) = viewModel.loadedContent {
            deleteConflictView(
                file: file,
                kind: kind,
                labels: labels,
                oursPreview: oursPreview,
                theirsPreview: theirsPreview,
                isBinary: isBinary
            )
        } else if let file = viewModel.selectedFile,
                  case .binaryOrTooLarge(let reason, let labels, let oursBytes, let theirsBytes, let workingBytes) = viewModel.loadedContent {
            binaryOrLargeConflictView(
                file: file,
                reason: reason,
                labels: labels,
                oursBytes: oursBytes,
                theirsBytes: theirsBytes,
                workingBytes: workingBytes
            )
        } else {
            Text(String(localized: "Select a conflicted file to resolve"))
                .font(.system(size: 13))
                .foregroundStyle(palette.textMuted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var wincStatusBar: some View {
        let snap = editorController.snapshot
        return VStack(spacing: 0) {
            Rectangle().fill(palette.border).frame(height: 1)
            HStack(spacing: 10) {
                Text(String(localized: "Editable"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.gitAdded)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(palette.gitAdded.opacity(0.14)))

                Spacer()

                Text(String(
                    format: String(localized: "Ln %lld, Col %lld"),
                    Int(snap.cursorLine),
                    Int(snap.cursorCol)
                ))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(palette.textMuted)

                if !snap.languageName.isEmpty {
                    Text(snap.languageName)
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textMuted)
                }

                if !snap.encodingName.isEmpty {
                    Text(snap.encodingName)
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textMuted)
                }

                if !snap.lineEndingName.isEmpty {
                    Text(snap.lineEndingName)
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textMuted)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 24)
            .background(palette.headerBg)
        }
    }

    private var allResolvedEmptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 42))
                .foregroundStyle(palette.gitAdded)

            Text(String(localized: "All conflicts resolved"))
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(palette.text)

            Text(String(localized: "Every conflicted file has been staged and is ready to continue."))
                .font(.system(size: 12.5))
                .foregroundStyle(palette.textMuted)

            HStack(spacing: 10) {
                if let op = viewModel.operation, let onContinue = viewModel.onContinueOperation {
                    Button(op.continueButtonTitle) {
                        onContinue()
                        onClose()
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button(String(localized: "Close")) {
                    onClose()
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Delete Conflict View (DU / UD / DD)

    private func deleteConflictView(
        file: GitConflictFileEntry,
        kind: GitConflictKind,
        labels: GitConflictSideLabels,
        oursPreview: String?,
        theirsPreview: String?,
        isBinary: Bool
    ) -> some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                Image(systemName: "doc.badge.ellipsis")
                    .font(.system(size: 30))
                    .foregroundStyle(palette.gitConflict)

                Text(file.displayPath)
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.text)
                    .textSelection(.enabled)

                Text(deleteConflictDescription(for: kind))
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.textMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 520)
            }

            HStack(spacing: 12) {
                switch kind {
                case .deletedByUs:
                    Button(String(localized: "Delete File (Accept Yours)")) {
                        viewModel.deleteConflictedFile(file)
                    }
                    .buttonStyle(.bordered)
                    Button(String(localized: "Keep Theirs")) {
                        viewModel.acceptTheirs(file: file)
                    }
                    .buttonStyle(.borderedProminent)
                case .deletedByThem:
                    Button(String(localized: "Keep Yours")) {
                        viewModel.acceptOurs(file: file)
                    }
                    .buttonStyle(.borderedProminent)
                    Button(String(localized: "Delete File (Accept Theirs)")) {
                        viewModel.deleteConflictedFile(file)
                    }
                    .buttonStyle(.bordered)
                case .bothDeleted:
                    Button(String(localized: "Confirm Delete")) {
                        viewModel.deleteConflictedFile(file)
                    }
                    .buttonStyle(.borderedProminent)
                default:
                    Button(String(localized: "Accept Yours")) {
                        viewModel.acceptOurs(file: file)
                    }
                    .buttonStyle(.bordered)
                    Button(String(localized: "Accept Theirs")) {
                        viewModel.acceptTheirs(file: file)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .disabled(viewModel.isApplying)

            if (oursPreview ?? theirsPreview) != nil, !isBinary {
                WincDeleteConflictPreviewBox(
                    title: oursPreview != nil ? labels.leftTitle : labels.rightTitle,
                    displayName: file.displayPath,
                    text: oursPreview ?? theirsPreview ?? "",
                    palette: palette
                )
                .frame(maxWidth: 880, maxHeight: 420)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func deleteConflictDescription(for kind: GitConflictKind) -> String {
        switch kind {
        case .deletedByUs:
            return String(localized: "This file was deleted on your side, but modified on the incoming side.")
        case .deletedByThem:
            return String(localized: "This file was modified on your side, but deleted on the incoming side.")
        case .bothDeleted:
            return String(localized: "This file was deleted on both sides.")
        default:
            return String(localized: "Choose which version of this conflicted file to keep.")
        }
    }

    // MARK: Binary / Large File Conflict View

    private func binaryOrLargeConflictView(
        file: GitConflictFileEntry,
        reason: GitLoadedConflictContent.BinaryOrLargeReason,
        labels: GitConflictSideLabels,
        oursBytes: Int?,
        theirsBytes: Int?,
        workingBytes: Int?
    ) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "doc.zipper")
                .font(.system(size: 32))
                .foregroundStyle(palette.gitConflict)

            Text(file.displayPath)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.text)
                .textSelection(.enabled)

            Text(reason == .binary
                 ? String(localized: "Binary file conflicts cannot be merged line by line. Choose a version to keep.")
                 : String(localized: "This file exceeds the 4 MB limit for interactive three-way text merge. Choose a version to keep."))
                .font(.system(size: 12.5))
                .foregroundStyle(palette.textMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)

            HStack(spacing: 16) {
                sizeInfoCard(title: labels.leftTitle, bytes: oursBytes)
                sizeInfoCard(title: String(localized: "Working Tree"), bytes: workingBytes)
                sizeInfoCard(title: labels.rightTitle, bytes: theirsBytes)
            }

            HStack(spacing: 10) {
                Button(String(localized: "Accept Yours")) {
                    viewModel.acceptOurs(file: file)
                }
                .buttonStyle(.borderedProminent)
                Button(String(localized: "Accept Theirs")) {
                    viewModel.acceptTheirs(file: file)
                }
                .buttonStyle(.borderedProminent)
                Button(String(localized: "Keep Working Tree & Mark Resolved")) {
                    viewModel.markWorkingTreeAsResolved(file)
                }
                .buttonStyle(.bordered)
            }
            .disabled(viewModel.isApplying)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sizeInfoCard(title: String, bytes: Int?) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.textMuted)
            Text(bytes.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
                 ?? String(localized: "Missing"))
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.text)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(palette.cardBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 1)
                )
        )
    }

    private func toastBanner(message: String, isError: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(isError ? palette.gitDeleted : palette.gitAdded)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.text)
                .lineLimit(2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.popupBg)
                .shadow(color: Color.black.opacity(0.25), radius: 10, y: 4)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 1)
                )
        )
    }
}

/// Renders surviving file content for delete/modify conflicts using Winc's native renderer.
private struct WincDeleteConflictPreviewBox: View {
    let title: String
    let displayName: String
    let text: String
    let palette: WincGitPalette
    @StateObject private var previewController = WincEditorController()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.textMuted)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.headerBg)
            Rectangle().fill(palette.border).frame(height: 1)
            WincEditorView(controller: previewController)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.border, lineWidth: 1)
        )
        .onAppear { loadPreview() }
        .onChange(of: text) { _, _ in loadPreview() }
    }

    private func loadPreview() {
        let data = Data(text.utf8)
        previewController.openMemoryDiff(
            oldBytes: data,
            newBytes: data,
            displayName: displayName,
            layout: .inline
        )
    }
}
