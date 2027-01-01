import AppKit
import AdeckHUD
import Combine
import CoreServices
import SwiftUI
import UniformTypeIdentifiers

/// Controls how `WincWorkspaceView` integrates with its host container.
///
/// - `.floatingWindow`: Hosted inside `FilePreviewController`'s borderless-titlebar
///   window where `WincWorkspaceTabBarView` renders its own macOS traffic lights
///   and drag region identically in windowed and full-screen modes.
/// - `.embeddedInTerminal`: Hosted inside an in-window terminal top tab without
///   macOS traffic lights or a duplicate tab strip; displays a compact file
///   breadcrumb alongside Winc's mode and utility toolbar.
enum WincWorkspaceChromeMode: Equatable, Sendable {
    case floatingWindow
    case embeddedInTerminal
}

/// Host delegate callbacks decoupling `WincWorkspaceController` from floating-panel
/// lifecycle so the same multi-tab workspace can be hosted in a floating window or
/// embedded inside a terminal split/tab.
@MainActor
protocol WincWorkspaceDelegate: AnyObject {
    func workspace(
        _ workspace: WincWorkspaceController,
        openWithSystemApp url: URL,
        systemOpenKind: SystemOpenKind
    )
    func workspace(_ workspace: WincWorkspaceController, openPreviewSettingsFor url: URL)
    func workspaceDidRequestCloseWindow(_ workspace: WincWorkspaceController)
    func workspaceDidRequestMinimizeWindow(_ workspace: WincWorkspaceController)
    func workspaceDidRequestToggleFullScreen(_ workspace: WincWorkspaceController, zoomInstead: Bool)
    func workspace(_ workspace: WincWorkspaceController, activeTitleDidChange title: String)
    /// Optional hook allowing an embedded host to open another local file in a
    /// sibling top tab instead of appending inside this workspace's internal tab list.
    /// Return `true` if handled externally.
    func workspace(
        _ workspace: WincWorkspaceController,
        didRequestOpenExternalFile url: URL,
        kind: FilePreviewKind,
        systemOpenKind: SystemOpenKind,
        lineRange: FileLineRange?
    ) -> Bool
}

extension WincWorkspaceDelegate {
    func workspaceDidRequestMinimizeWindow(_ workspace: WincWorkspaceController) {}
    func workspaceDidRequestToggleFullScreen(_ workspace: WincWorkspaceController, zoomInstead: Bool) {}
    func workspace(_ workspace: WincWorkspaceController, activeTitleDidChange title: String) {}
    func workspace(
        _ workspace: WincWorkspaceController,
        didRequestOpenExternalFile url: URL,
        kind: FilePreviewKind,
        systemOpenKind: SystemOpenKind,
        lineRange: FileLineRange?
    ) -> Bool { false }
}

/// Visual theme tokens aligned with upstream Winc (`WINC_NIGHT` / `WINC_DAY`).
struct WincChromePalette {
    let isDark: Bool
    let frameBg: Color
    let surfaceBg: Color
    let popupBg: Color
    let tabFill: Color
    let tabDivider: Color
    let text: Color
    let textMuted: Color
    let textDim: Color
    let accent: Color
    let border: Color
    let hoverBg: Color
    let pillBg: Color

    static func forScheme(_ scheme: ColorScheme, themeBgRGB: UInt32? = nil) -> Self {
        let isDark = (scheme == .dark)
        let surfaceRGB = AdeckTerminalTheme.resolvedBackgroundRGB(
            isDark: isDark,
            overrideRGB: themeBgRGB
        )
        let frameRGB = AdeckThemeColorMath.frameBackgroundRGB(
            isDark: isDark,
            surfaceRGB: surfaceRGB
        )
        if isDark {
            let popupRGB = AdeckThemeColorMath.mixRGB(surfaceRGB, 0xFFFFFF, t: 0.06)
            let textRGB = AdeckThemeColorMath.mixRGB(
                AdeckTerminalTheme.resolvedForegroundRGB(isDark: true),
                0xF2F5FA,
                t: 0.45
            )
            let textMutedRGB = AdeckThemeColorMath.mixRGB(textRGB, surfaceRGB, t: 0.36)
            let textDimRGB = AdeckThemeColorMath.mixRGB(textRGB, surfaceRGB, t: 0.56)
            let tabFillRGB = AdeckThemeColorMath.mixRGB(surfaceRGB, 0x47B8DB, t: 0.14)
            return Self(
                isDark: true,
                frameBg: AdeckThemeColorMath.color(rgb: frameRGB),
                surfaceBg: AdeckThemeColorMath.color(rgb: surfaceRGB),
                popupBg: AdeckThemeColorMath.color(rgb: popupRGB),
                // Tinted active tab fill aligned with AdeckHighlight crisp cyan-blue.
                tabFill: AdeckThemeColorMath.color(rgb: tabFillRGB),
                tabDivider: Color.white.opacity(0.08),
                text: AdeckThemeColorMath.color(rgb: textRGB),
                textMuted: AdeckThemeColorMath.color(rgb: textMutedRGB),
                textDim: AdeckThemeColorMath.color(rgb: textDimRGB),
                accent: AdeckHighlight.darkForeground,
                border: Color.white.opacity(0.08),
                hoverBg: Color.white.opacity(0.07),
                pillBg: Color.white.opacity(0.06)
            )
        } else {
            let isNearWhite = AdeckThemeColorMath.luma(surfaceRGB) > 0.96
            let popupRGB = isNearWhite
                ? UInt32(0xFFFFFF)
                : AdeckThemeColorMath.mixRGB(surfaceRGB, 0xFFFFFF, t: 0.65)
            let textRGB = AdeckThemeColorMath.mixRGB(
                AdeckTerminalTheme.resolvedForegroundRGB(isDark: false),
                0x161B22,
                t: 0.45
            )
            let textMutedRGB = AdeckThemeColorMath.mixRGB(textRGB, surfaceRGB, t: 0.36)
            let textDimRGB = AdeckThemeColorMath.mixRGB(textRGB, surfaceRGB, t: 0.54)
            let tabFillRGB = AdeckThemeColorMath.mixRGB(surfaceRGB, 0x2485A8, t: 0.12)
            return Self(
                isDark: false,
                frameBg: AdeckThemeColorMath.color(rgb: frameRGB),
                surfaceBg: AdeckThemeColorMath.color(rgb: surfaceRGB),
                popupBg: AdeckThemeColorMath.color(rgb: popupRGB),
                // Tinted active tab fill aligned with AdeckHighlight crisp cyan-blue.
                tabFill: AdeckThemeColorMath.color(rgb: tabFillRGB),
                tabDivider: Color.black.opacity(0.10),
                text: AdeckThemeColorMath.color(rgb: textRGB),
                textMuted: AdeckThemeColorMath.color(rgb: textMutedRGB),
                textDim: AdeckThemeColorMath.color(rgb: textDimRGB),
                accent: AdeckHighlight.lightForeground,
                border: Color.black.opacity(0.08),
                hoverBg: Color.black.opacity(0.05),
                pillBg: Color.black.opacity(0.05)
            )
        }
    }
}

/// Persisted user preferences for Winc editor view features
/// (Word Wrap, Sticky Scroll, Minimap, Inline Git Blame).
enum WincEditorViewPreferences {
    static let wordWrapKey = "adeck.wincEditor.wordWrap"
    static let stickyScrollKey = "adeck.wincEditor.stickyScroll"
    static let minimapKey = "adeck.wincEditor.minimap"
    static let inlineBlameKey = "adeck.wincEditor.inlineBlame"

    static func boolValue(
        forKey key: String,
        default defaultValue: Bool,
        defaults: UserDefaults = .standard
    ) -> Bool {
        if defaults.object(forKey: key) == nil {
            return defaultValue
        }
        return defaults.bool(forKey: key)
    }

    static var wordWrap: Bool {
        get { boolValue(forKey: wordWrapKey, default: true) }
        set { UserDefaults.standard.set(newValue, forKey: wordWrapKey) }
    }

    static var stickyScroll: Bool {
        get { boolValue(forKey: stickyScrollKey, default: true) }
        set { UserDefaults.standard.set(newValue, forKey: stickyScrollKey) }
    }

    static var minimap: Bool {
        get { boolValue(forKey: minimapKey, default: true) }
        set { UserDefaults.standard.set(newValue, forKey: minimapKey) }
    }

    static var inlineBlame: Bool {
        get { boolValue(forKey: inlineBlameKey, default: true) }
        set { UserDefaults.standard.set(newValue, forKey: inlineBlameKey) }
    }

    static let commonEncodings: [String] = [
        "UTF-8",
        "UTF-8 BOM",
        "UTF-16 LE",
        "UTF-16 BE",
        "GB18030",
        "GBK",
        "Big5",
        "Shift_JIS",
        "EUC-JP",
        "EUC-KR",
        "windows-1252",
    ]
}

/// Represents a single open file tab inside `WincWorkspaceController`.
@MainActor
final class WincWorkspaceTab: ObservableObject, Identifiable {
    let id = UUID()
    @Published var url: URL
    let kind: FilePreviewKind
    let systemOpenKind: SystemOpenKind
    /// Repository root and normalized path shared with `DiffReviewAnnotationStore`.
    let resolvedReviewPath: DiffReviewPathResolver.Resolved

    /// Native Rust Winc editor/preview controller (used for all file formats and HTML source).
    let wincController: WincEditorController
    /// Native AVFoundation audio player controller (created only for `.audio` tabs).
    let audioController: AudioPreviewController?
    /// Per-tab search state (shared between Winc search and HTML WebView search).
    let searchController: FilePreviewSearchController

    /// For `.html` tabs, toggles between rendered WebView (`false`) and Winc source editor (`true`).
    @Published var showHTMLSource: Bool = false
    /// Incremented when an `.html` file changes on disk while rendered in WebView mode.
    @Published var htmlReloadToken: Int = 0
    /// User-dismissed state for the deleted-on-disk banner (reset if deleted again or reloaded).
    @Published var isDeletedOnDiskBannerDismissed: Bool = false
    /// Tracks external deletion for formats not managed by `WincEmbed`'s disk stamp
    /// (audio, ImageIO fallback images, and WebView HTML when Winc failed to open).
    @Published private(set) var fallbackDiskDeleted: Bool = false
    /// Non-nil when the file failed to open in Winc.
    @Published var loadError: String? = nil
    /// Brief inline toast (e.g. "Saved", "Copied", JSON format error).
    @Published var statusBanner: String? = nil
    @Published var statusBannerIsError: Bool = false

    /// Find & Replace panel state.
    @Published var isReplaceExpanded: Bool = false
    @Published var replaceText: String = ""
    /// Go to Line (`⌃G`) floating popover state.
    @Published var isGoToLinePresented: Bool = false
    @Published var goToLineInput: String = ""
    @Published var goToLineFocusToken: Int = 0
    /// Go to Symbol / Outline (`⌘⇧O`) floating popover state.
    @Published var isOutlinePresented: Bool = false
    @Published var outlineSymbols: [WincDocumentSymbol] = []
    @Published var outlineFocusToken: Int = 0
    /// True while an asynchronous external formatter (`rustfmt`, `prettier`, etc.) is running.
    @Published var isFormatting: Bool = false
    /// True while an asynchronous `git blame` job is running for this tab.
    @Published var isBlameLoading: Bool = false
    /// Commit selected by clicking inside the Git Blame gutter.
    @Published var inspectedBlameCommit: WincBlameCommitInfo? = nil

    private var formatTask: Task<Void, Never>?
    private var blameTask: Task<Void, Never>?
    private var fallbackDiskStamp: (modified: Date?, size: UInt64)?
    private var bannerTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    var isInDiskConflict: Bool {
        kind != .audio && wincController.snapshot.inConflict
    }

    var isDeletedOnDisk: Bool {
        (wincController.snapshot.deletedOnDisk || fallbackDiskDeleted) && !isDeletedOnDiskBannerDismissed
    }

    var usesNativeWinc: Bool {
        if kind == .audio {
            return false
        }
        if kind == .html {
            return showHTMLSource
        }
        return true
    }

    var isDirty: Bool {
        guard kind != .audio else { return false }
        return wincController.snapshot.isDirty
    }

    var canFormatJSON: Bool {
        url.pathExtension.lowercased() == "json" && usesNativeWinc
    }

    var canFormatDocument: Bool {
        guard usesNativeWinc else { return false }
        let snap = wincController.snapshot
        return snap.mode == .file && !snap.isReadOnly && snap.canEditSource
    }

    var canShowSourceControls: Bool {
        guard usesNativeWinc else { return false }
        let snap = wincController.snapshot
        return snap.mode == .file && snap.canEditSource
    }

    var canReplaceInFile: Bool {
        guard usesNativeWinc else { return false }
        let snap = wincController.snapshot
        return snap.mode == .file && !snap.isReadOnly && snap.canEditSource && snap.previewMode != .preview
    }

    var canShowGitBlame: Bool {
        canShowSourceControls
            && resolvedReviewPath.repositoryRoot != nil
            && RemoteFileCache.shared.origin(for: url) == nil
    }

    var supportsSearch: Bool {
        if kind == .audio { return false }
        if kind == .html { return true }
        let snap = wincController.snapshot
        switch snap.previewKind {
        case .image, .pdf:
            return false
        case .svg:
            return snap.previewMode != .preview
        case .none, .markdown, .table, .document:
            return true
        }
    }

    var supportsReviewAnnotations: Bool {
        guard usesNativeWinc else { return false }
        let snap = wincController.snapshot
        if (snap.previewKind == .image || snap.previewKind == .pdf),
           snap.previewMode != .source {
            return false
        }
        return true
    }

    var fileName: String {
        url.lastPathComponent
    }

    var tabIconName: String {
        switch kind {
        case .markdown:
            return "number"
        case .document:
            let ext = url.pathExtension.lowercased()
            if ext == "xlsx" || ext == "xlsm" {
                return "tablecells"
            }
            return "doc.richtext"
        case .html:
            return "globe"
        case .image, .svg:
            return "photo"
        case .audio:
            return "waveform"
        case .code:
            let ext = url.pathExtension.lowercased()
            if ext == "csv" || ext == "tsv" {
                return "tablecells"
            }
            return "chevron.left.forwardslash.chevron.right"
        }
    }

    init(
        url: URL,
        kind: FilePreviewKind,
        systemOpenKind: SystemOpenKind,
        initialPreviewMode: WincEditorPreviewMode? = nil,
        lineRange: FileLineRange? = nil,
        onHostAction: @escaping (WincEditorHostAction) -> Void
    ) {
        self.url = url
        self.kind = kind
        self.systemOpenKind = systemOpenKind
        self.resolvedReviewPath = DiffReviewPathResolver.resolve(url: url)
        if kind == .html, lineRange != nil {
            self.showHTMLSource = true
        }

        let controller = WincEditorController(fontSize: 13.0)
        controller.onHostAction = onHostAction
        controller.setWordWrap(WincEditorViewPreferences.wordWrap)
        controller.setStickyScroll(WincEditorViewPreferences.stickyScroll)
        controller.setMinimap(WincEditorViewPreferences.minimap)
        controller.setInlineBlameVisible(WincEditorViewPreferences.inlineBlame)
        if kind == .audio {
            self.audioController = AudioPreviewController(url: url)
        } else {
            self.audioController = nil
            let opened: Bool
            if kind == .image {
                opened = controller.openImageFileWithFallback(url: url)
            } else {
                let path = url.path(percentEncoded: false)
                opened = controller.openFile(path: path, initialMode: initialPreviewMode)
            }
            if !opened {
                self.loadError = controller.snapshot.lastError
                    ?? String(localized: "Unable to open this file in Winc.")
            } else if let lineRange {
                controller.highlightLines(lineRange)
            }
        }
        self.wincController = controller

        let searchEnabled = kind != .image && kind != .audio
        self.searchController = FilePreviewSearchController(supportsSearch: searchEnabled)
        self.fallbackDiskStamp = Self.readDiskStamp(for: url)

        wincController.onSaveRequested = { [weak self] in
            self?.saveWithConflictCheck() ?? false
        }
        wincController.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        wincController.onSaved = { [weak self] in
            guard let self else { return }
            self.fallbackDiskStamp = Self.readDiskStamp(for: self.url)
            self.fallbackDiskDeleted = false
            self.isDeletedOnDiskBannerDismissed = false
            if let origin = RemoteFileCache.shared.origin(for: self.url) {
                let hostLabel = origin.endpoint.formattedHostLabel
                self.flashBanner(String(localized: "Saving to \(hostLabel)…"), isError: false)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard let result = await RemoteFileCache.shared.uploadSavedFile(at: self.url) else { return }
                    switch result {
                    case .saved:
                        self.flashBanner(String(localized: "Saved to \(hostLabel)"), isError: false)
                    case .conflict:
                        self.flashBanner(
                            String(localized: "Remote file changed on \(hostLabel)"),
                            isError: true
                        )
                    case .failed(let message):
                        self.flashBanner(message, isError: true)
                    }
                }
            } else {
                self.flashBanner(String(localized: "Saved"), isError: false)
                if self.wincController.snapshot.blameGutterVisible
                    || self.wincController.snapshot.inlineBlameVisible {
                    self.refreshBlame(debounceMs: 0)
                }
            }
        }
        observeBlameRefresh()
        searchController.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        if WincEditorViewPreferences.inlineBlame && canShowGitBlame {
            refreshBlame(debounceMs: 150)
        }

        WincDiskFileWatcher.shared.register(id: id, url: url) { [weak self] in
            self?.checkDiskSync()
        }
    }

    private struct BlameRefreshKey: Equatable {
        let lineCount: UInt64
        let isDirty: Bool
    }

    private func observeBlameRefresh() {
        wincController.$snapshot
            .map { BlameRefreshKey(lineCount: $0.lineCount, isDirty: $0.isDirty) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                let snap = self.wincController.snapshot
                if snap.blameGutterVisible || snap.inlineBlameVisible {
                    self.refreshBlame(debounceMs: 1000)
                }
            }
            .store(in: &cancellables)
    }

    private static func readDiskStamp(for url: URL) -> (modified: Date?, size: UInt64)? {
        let path = url.path(percentEncoded: false)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return nil
        }
        let mod = attrs[.modificationDate] as? Date
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return (mod, size)
    }

    func checkDiskSync() {
        // Remote cached files synchronize via RemoteFileCache on save rather than local FSEvents.
        guard RemoteFileCache.shared.origin(for: url) == nil else { return }

        if kind == .audio {
            guard let next = Self.readDiskStamp(for: url) else {
                if !fallbackDiskDeleted {
                    fallbackDiskDeleted = true
                    isDeletedOnDiskBannerDismissed = false
                }
                return
            }
            let wasDeleted = fallbackDiskDeleted
            fallbackDiskDeleted = false
            if wasDeleted || next.modified != fallbackDiskStamp?.modified || next.size != fallbackDiskStamp?.size {
                fallbackDiskStamp = next
                isDeletedOnDiskBannerDismissed = false
                audioController?.reload()
                loadError = nil
                flashBanner(String(localized: "Reloaded from disk"), isError: false)
            }
            return
        }

        let res = wincController.syncWithDisk()
        switch res {
        case .unchanged:
            // macOS ImageIO fallback formats (HEIC/TIFF/ICNS) load via `openImageRGBA` without a
            // Rust disk stamp, so track them via `fallbackDiskStamp`.
            let ext = url.pathExtension.lowercased()
            if kind == .image && !FilePreviewKind.wincNativeImageExtensions.contains(ext) {
                guard let next = Self.readDiskStamp(for: url) else {
                    if !fallbackDiskDeleted {
                        fallbackDiskDeleted = true
                        isDeletedOnDiskBannerDismissed = false
                    }
                    return
                }
                let wasDeleted = fallbackDiskDeleted
                fallbackDiskDeleted = false
                if wasDeleted || next.modified != fallbackDiskStamp?.modified || next.size != fallbackDiskStamp?.size {
                    fallbackDiskStamp = next
                    isDeletedOnDiskBannerDismissed = false
                    let savedZoom = wincController.snapshot.previewZoom
                    if wincController.openImageFileWithFallback(url: url) {
                        if savedZoom > 0 && abs(savedZoom - 1.0) > 0.001 {
                            wincController.setZoom(savedZoom)
                        }
                        loadError = nil
                        flashBanner(String(localized: "Reloaded from disk"), isError: false)
                    }
                }
            }
        case .reloaded:
            loadError = nil
            fallbackDiskDeleted = false
            isDeletedOnDiskBannerDismissed = false
            fallbackDiskStamp = Self.readDiskStamp(for: url)
            if kind == .html && !showHTMLSource {
                htmlReloadToken &+= 1
            }
            if searchController.isPresented && usesNativeWinc {
                refreshWincSearchResult()
            }
            if wincController.snapshot.blameGutterVisible
                || wincController.snapshot.inlineBlameVisible {
                refreshBlame(debounceMs: 0)
            }
            flashBanner(String(localized: "Reloaded from disk"), isError: false)
        case .conflict:
            fallbackDiskDeleted = false
            isDeletedOnDiskBannerDismissed = false
        case .deleted:
            isDeletedOnDiskBannerDismissed = false
        case .error:
            break
        }
    }

    @discardableResult
    func saveWithConflictCheck() -> Bool {
        guard kind != .audio else { return false }
        if wincController.checkOverwrite() {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(
                format: String(localized: "\"%@\" has been modified on disk."),
                fileName
            )
            alert.informativeText = String(
                localized: "Saving now will overwrite the external changes on disk. You can compare both versions before deciding."
            )
            alert.addButton(withTitle: String(localized: "Compare"))
            alert.addButton(withTitle: String(localized: "Overwrite"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                compareWithDisk()
                return false
            case .alertSecondButtonReturn:
                wincController.keepMine()
                return wincController.save()
            default:
                return false
            }
        }
        return wincController.save()
    }

    func resolveConflictUseDiskVersion() {
        if wincController.takeDiskVersion() {
            loadError = nil
            fallbackDiskDeleted = false
            isDeletedOnDiskBannerDismissed = false
            fallbackDiskStamp = Self.readDiskStamp(for: url)
            if kind == .html && !showHTMLSource {
                htmlReloadToken &+= 1
            }
            if searchController.isPresented && usesNativeWinc {
                refreshWincSearchResult()
            }
            flashBanner(String(localized: "Loaded disk version (⌘Z to undo)"), isError: false)
        } else {
            let msg = wincController.snapshot.lastError
                ?? String(localized: "Unable to reload file.")
            flashBanner(msg, isError: true)
        }
    }

    func resolveConflictKeepMine() {
        wincController.keepMine()
        flashBanner(String(localized: "Keeping your edits"), isError: false)
    }

    func compareWithDisk() {
        guard let diskText = wincController.copyDiskText(),
              let localText = wincController.copyAllText(maxBytes: 16 * 1024 * 1024) else {
            flashBanner(String(localized: "Unable to compare with disk version."), isError: true)
            return
        }
        if diskText == localText {
            if wincController.takeDiskVersion() {
                flashBanner(String(localized: "Disk version matches your edits"), isError: false)
            }
            return
        }
        guard let patch = AgentTranscriptDiffParser.unifiedDiff(
            path: fileName,
            oldText: diskText,
            newText: localText
        ) else {
            if wincController.takeDiskVersion() {
                flashBanner(String(localized: "Disk version matches your edits"), isError: false)
            }
            return
        }
        let entry = DiffReviewEntry(
            id: "disk-conflict:\(id.uuidString)",
            path: fileName,
            status: .modified,
            initialContent: DiffReviewContent(
                patch: patch,
                oldContent: Data(diskText.utf8),
                newContent: Data(localText.utf8)
            )
        )
        DiffReviewWindowController.shared.present(
            sourceTitle: String(localized: "Disk Version vs. Unsaved Edits"),
            entries: [entry],
            selectedID: entry.id,
            over: NSApp.keyWindow
        )
    }

    func reloadFromDisk() {
        if kind == .audio {
            audioController?.reload()
            loadError = nil
            fallbackDiskDeleted = false
            isDeletedOnDiskBannerDismissed = false
            fallbackDiskStamp = Self.readDiskStamp(for: url)
            flashBanner(String(localized: "Reloaded"), isError: false)
            return
        }
        guard confirmDiscardOrSaveIfDirty() else { return }
        let opened: Bool
        if kind == .image {
            opened = wincController.openImageFileWithFallback(url: url)
        } else {
            let currentMode = wincController.snapshot.previewMode
            opened = wincController.openFile(
                path: url.path(percentEncoded: false),
                initialMode: currentMode
            )
        }
        if opened {
            loadError = nil
            fallbackDiskDeleted = false
            isDeletedOnDiskBannerDismissed = false
            fallbackDiskStamp = Self.readDiskStamp(for: url)
            if kind == .html && !showHTMLSource {
                htmlReloadToken &+= 1
            }
            if searchController.isPresented && usesNativeWinc {
                syncWincSearch()
            }
            flashBanner(String(localized: "Reloaded"), isError: false)
        } else {
            loadError = wincController.snapshot.lastError
                ?? String(localized: "Unable to reload file.")
            flashBanner(String(localized: "Reload failed"), isError: true)
        }
    }

    deinit {
        bannerTask?.cancel()
        formatTask?.cancel()
        blameTask?.cancel()
        let tabID = id
        Task { @MainActor in
            WincDiskFileWatcher.shared.unregister(id: tabID)
        }
    }

    func teardown() {
        bannerTask?.cancel()
        formatTask?.cancel()
        blameTask?.cancel()
        WincDiskFileWatcher.shared.unregister(id: id)
        audioController?.teardown()
    }

    func flashBanner(_ text: String, isError: Bool = false) {
        bannerTask?.cancel()
        statusBanner = text
        statusBannerIsError = isError
        bannerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(isError ? 3.0 : 1.6))
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
            self?.statusBannerIsError = false
        }
    }

    func openFind() {
        guard supportsSearch else { return }
        isGoToLinePresented = false
        isOutlinePresented = false
        searchController.open(seedFromSelection: true)
        guard usesNativeWinc else { return }
        if let sel = wincController.copySelection(),
           !sel.isEmpty,
           !sel.contains("\n") {
            searchController.query = sel
        }
        if !searchController.normalizedQuery.isEmpty {
            syncWincSearch()
        }
    }

    func openReplace() {
        guard canShowSourceControls else { return }
        if wincController.snapshot.previewMode == .preview && wincController.snapshot.canEditSource {
            wincController.setPreviewMode(.split)
        }
        isReplaceExpanded = true
        openFind()
    }

    func replaceCurrentMatch() {
        guard canReplaceInFile else { return }
        if wincController.replaceCurrent(with: replaceText) {
            refreshWincSearchResult()
        }
    }

    func replaceAllMatches() {
        guard canReplaceInFile else { return }
        let count = wincController.replaceAll(with: replaceText)
        refreshWincSearchResult()
        if count > 0 {
            flashBanner(
                String(format: String(localized: "Replaced %lld occurrences"), Int64(count)),
                isError: false
            )
        }
    }

    func openGoToLine() {
        guard canShowSourceControls else { return }
        isOutlinePresented = false
        let snap = wincController.snapshot
        goToLineInput = "\(max(1, snap.cursorLine))"
        isGoToLinePresented = true
        goToLineFocusToken &+= 1
    }

    func submitGoToLine() {
        let trimmed = goToLineInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            isGoToLinePresented = false
            return
        }
        let parts = trimmed.split(separator: ":", maxSplits: 1).map(String.init)
        if let line = Int(parts[0]), line > 0 {
            let col = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
            wincController.gotoLine(line, column: max(1, col))
            wincController.focus()
        }
        isGoToLinePresented = false
    }

    func openOutline() {
        guard canShowSourceControls else { return }
        isGoToLinePresented = false
        outlineSymbols = wincController.copySymbols()
        isOutlinePresented = true
        outlineFocusToken &+= 1
    }

    func jumpToSymbol(_ symbol: WincDocumentSymbol) {
        wincController.gotoLine(symbol.line, column: symbol.col)
        isOutlinePresented = false
        wincController.focus()
    }

    func toggleWordWrap() {
        let next = !wincController.snapshot.wordWrap
        WincEditorViewPreferences.wordWrap = next
        wincController.setWordWrap(next)
        flashBanner(
            next ? String(localized: "Word Wrap: On") : String(localized: "Word Wrap: Off"),
            isError: false
        )
    }

    func toggleStickyScroll() {
        let next = !wincController.snapshot.stickyScroll
        WincEditorViewPreferences.stickyScroll = next
        wincController.setStickyScroll(next)
    }

    func toggleMinimap() {
        let next = !wincController.snapshot.minimap
        WincEditorViewPreferences.minimap = next
        wincController.setMinimap(next)
    }

    func toggleBlameGutter() {
        guard canShowGitBlame else {
            flashBanner(String(localized: "Git Blame is only available inside a Git repository."), isError: true)
            return
        }
        if wincController.snapshot.previewMode == .preview && wincController.snapshot.canEditSource {
            wincController.setPreviewMode(.split)
        }
        let next = !wincController.snapshot.blameGutterVisible
        wincController.setBlameGutterVisible(next)
        if next {
            if !wincController.snapshot.hasBlameData {
                refreshBlame(debounceMs: 0)
            }
        } else {
            inspectedBlameCommit = nil
            if !wincController.snapshot.inlineBlameVisible {
                blameTask?.cancel()
                isBlameLoading = false
            }
        }
    }

    func toggleInlineBlame() {
        let next = !wincController.snapshot.inlineBlameVisible
        WincEditorViewPreferences.inlineBlame = next
        wincController.setInlineBlameVisible(next)
        if next {
            if canShowGitBlame && !wincController.snapshot.hasBlameData {
                refreshBlame(debounceMs: 0)
            }
        } else if !wincController.snapshot.blameGutterVisible {
            blameTask?.cancel()
            isBlameLoading = false
        }
    }

    func refreshBlame(debounceMs: UInt64 = 0) {
        guard canShowGitBlame,
              let repoRoot = resolvedReviewPath.repositoryRoot else {
            return
        }
        let filePath = url.path(percentEncoded: false)
        blameTask?.cancel()
        blameTask = Task { @MainActor [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
            }
            guard !Task.isCancelled, let self else { return }
            guard self.wincController.snapshot.blameGutterVisible
                    || self.wincController.snapshot.inlineBlameVisible else {
                return
            }
            guard let contents = self.wincController.copyAllText(maxBytes: 8 * 1024 * 1024) else {
                return
            }
            self.isBlameLoading = true
            let result = await Task.detached(priority: .utility) {
                WincEditorController.runGitBlameWire(
                    root: repoRoot,
                    path: filePath,
                    contents: contents
                )
            }.value
            guard !Task.isCancelled else { return }
            self.isBlameLoading = false
            guard self.wincController.snapshot.blameGutterVisible
                    || self.wincController.snapshot.inlineBlameVisible else {
                return
            }
            switch result {
            case .success(let wire):
                self.wincController.setBlameWire(wire)
            case .failure(let error):
                if self.wincController.snapshot.blameGutterVisible {
                    self.wincController.setBlameGutterVisible(false)
                    self.flashBanner(error.message, isError: true)
                }
            }
        }
    }

    func openBlameInGitLog() {
        guard let repoRoot = resolvedReviewPath.repositoryRoot else { return }
        let name = URL(fileURLWithPath: repoRoot).lastPathComponent
        let repo = GitLogRepository(id: repoRoot, name: name, path: repoRoot)
        inspectedBlameCommit = nil
        GitLogWindowController.shared.present(
            activeRepo: repo,
            allRepos: [repo],
            over: NSApp.keyWindow
        )
    }

    func convertLineEnding(crlf: Bool) {
        if wincController.setLineEnding(crlf: crlf) {
            flashBanner(
                crlf ? String(localized: "Line ending: CRLF") : String(localized: "Line ending: LF"),
                isError: false
            )
        } else if let err = wincController.snapshot.lastError {
            flashBanner(err, isError: true)
        }
    }

    func reopenWithEncoding(_ label: String) {
        guard confirmDiscardOrSaveIfDirty() else { return }
        if wincController.reopenWithEncoding(label) {
            flashBanner(
                String(format: String(localized: "Reopened as %@"), label),
                isError: false
            )
        } else {
            let err = wincController.snapshot.lastError
                ?? String(localized: "Unable to reopen with encoding.")
            flashBanner(err, isError: true)
        }
    }

    func setSaveEncoding(_ label: String) {
        if wincController.setSaveEncoding(label) {
            flashBanner(
                String(format: String(localized: "Save encoding: %@"), label),
                isError: false
            )
        } else {
            let err = wincController.snapshot.lastError
                ?? String(localized: "Some characters cannot be represented in this encoding.")
            flashBanner(err, isError: true)
        }
    }

    func formatDocument() {
        guard canFormatDocument, !isFormatting else { return }
        if canFormatJSON {
            formatJSON()
            return
        }
        guard let originalText = wincController.copyAllText(maxBytes: 8 * 1024 * 1024) else {
            flashBanner(String(localized: "File is too large to format."), isError: true)
            return
        }
        let filePath = url.path(percentEncoded: false)
        let rootPath = resolvedReviewPath.repositoryRoot
        let crlf = wincController.snapshot.lineEndingName.uppercased() == "CRLF"

        isFormatting = true
        flashBanner(String(localized: "Formatting…"), isError: false)
        formatTask?.cancel()
        formatTask = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                WincEditorController.formatExternalText(
                    path: filePath,
                    root: rootPath,
                    text: originalText,
                    crlf: crlf
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            self.isFormatting = false
            switch result {
            case .success(let output):
                // Do not overwrite if user typed while formatter was running.
                let latest = self.wincController.copyAllText(maxBytes: 8 * 1024 * 1024)
                guard latest == originalText else {
                    self.flashBanner(String(localized: "Skipped format (document changed)"), isError: false)
                    return
                }
                if output.text == originalText {
                    self.flashBanner(String(localized: "Already formatted"), isError: false)
                    return
                }
                if self.wincController.replaceAllText(output.text) {
                    if output.tool.isEmpty {
                        self.flashBanner(String(localized: "Formatted"), isError: false)
                    } else {
                        self.flashBanner(
                            String(format: String(localized: "Formatted with %@"), output.tool),
                            isError: false
                        )
                    }
                }
            case .failure(let error):
                self.flashBanner(error.message, isError: true)
            }
        }
    }

    func formatJSONCompact() {
        guard canFormatJSON else { return }
        wincController.runCommand(WINC_CMD_FORMAT_JSON_COMPACT)
        flashBanner(String(localized: "Compacted JSON"), isError: false)
    }

    func refreshWincSearchResult() {
        guard usesNativeWinc else { return }
        guard searchController.isPresented && !searchController.normalizedQuery.isEmpty else {
            searchController.updateResult(.empty)
            return
        }
        let snap = wincController.snapshot
        searchController.updateResult(
            PreviewWebSearchResult(
                count: Int(snap.searchMatches),
                activeIndex: max(snap.searchCurrent, 0),
                error: snap.searchHasError ? String(localized: "Invalid") : nil
            )
        )
    }

    func syncWincSearch() {
        guard usesNativeWinc else { return }
        if !searchController.isPresented || searchController.normalizedQuery.isEmpty {
            wincController.setSearch(query: "", options: searchController.options)
            searchController.updateResult(.empty)
            return
        }
        wincController.setSearch(
            query: searchController.normalizedQuery,
            options: searchController.options
        )
        refreshWincSearchResult()
    }

    func stepWincSearch(backwards: Bool) {
        guard usesNativeWinc else { return }
        wincController.searchNext(backwards: backwards)
        refreshWincSearchResult()
    }

    func formatJSON() {
        guard canFormatJSON else { return }
        guard let raw = wincController.copyAllText(maxBytes: FilePreviewKind.maxFormatJSONBytes) else {
            flashBanner(String(localized: "File is too large to format."), isError: true)
            return
        }
        do {
            let formatted = try FilePreviewKind.formattedJSON(raw)
            if wincController.replaceAllText(formatted) {
                flashBanner(String(localized: "Formatted JSON"), isError: false)
            }
        } catch {
            flashBanner(String(localized: "Invalid JSON"), isError: true)
        }
    }

    func confirmDiscardOrSaveIfDirty() -> Bool {
        guard wincController.snapshot.isDirty else {
            return true
        }
        return DiffReviewWindowController.confirmDiscardOrSave(
            fileName: fileName,
            save: { self.saveWithConflictCheck() }
        )
    }
}

/// Shared, deduplicated parent-directory FSEventStream watcher for all open `WincWorkspaceTab`s.
///
/// Uses at most one FSEventStream across the entire app (watching only the deduplicated parent
/// directories of currently open preview/editor tabs), coalesces rapid atomic-save bursts per tab,
/// re-checks on app activation, and completely tears down the OS stream when the last tab closes.
@MainActor
final class WincDiskFileWatcher {
    static let shared = WincDiskFileWatcher()

    private struct Entry {
        let standardizedPath: String
        let parentDirectory: String
        let onChange: () -> Void
    }

    private nonisolated static let eventQueue = DispatchQueue(
        label: "dev.adeck.winc.disk-watcher",
        qos: .utility
    )

    private var entries: [UUID: Entry] = [:]
    private var watchedDirectories: [String] = []
    private nonisolated(unsafe) var stream: FSEventStreamRef?
    private var appActiveObserver: NSObjectProtocol?
    private var pendingDebounceTasks: [UUID: Task<Void, Never>] = [:]

    private init() {}

    func register(id: UUID, url: URL, onChange: @escaping () -> Void) {
        guard RemoteFileCache.shared.origin(for: url) == nil else { return }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let path = resolved.path(percentEncoded: false)
        let parent = resolved.deletingLastPathComponent().path(percentEncoded: false)
        guard !parent.isEmpty else { return }

        entries[id] = Entry(standardizedPath: path, parentDirectory: parent, onChange: onChange)
        installAppActiveObserverIfNeeded()
        rebuildStreamIfNeeded()
    }

    func unregister(id: UUID) {
        pendingDebounceTasks.removeValue(forKey: id)?.cancel()
        guard entries.removeValue(forKey: id) != nil else { return }
        rebuildStreamIfNeeded()
        if entries.isEmpty {
            removeAppActiveObserver()
        }
    }

    private func installAppActiveObserverIfNeeded() {
        guard appActiveObserver == nil else { return }
        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.notifyAllRegisteredTabs()
            }
        }
    }

    private func removeAppActiveObserver() {
        if let observer = appActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            appActiveObserver = nil
        }
    }

    private func notifyAllRegisteredTabs() {
        for id in Array(entries.keys) {
            scheduleTabCheck(id: id, delayMs: 0)
        }
    }

    private func rebuildStreamIfNeeded() {
        let nextDirs = Array(Set(entries.values.map(\.parentDirectory))).sorted()
        guard nextDirs != watchedDirectories else { return }
        stopStream()
        watchedDirectories = nextDirs
        guard !nextDirs.isEmpty else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let flags = kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagWatchRoot
            | kFSEventStreamCreateFlagNoDefer

        let callback: FSEventStreamCallback = { _, clientInfo, numEvents, eventPaths, eventFlags, _ in
            guard let clientInfo, numEvents > 0 else { return }
            let watcher = Unmanaged<WincDiskFileWatcher>.fromOpaque(clientInfo).takeUnretainedValue()
            let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
            var rescanAll = false
            let rescanMask = UInt32(
                kFSEventStreamEventFlagMustScanSubDirs
                    | kFSEventStreamEventFlagUserDropped
                    | kFSEventStreamEventFlagKernelDropped
                    | kFSEventStreamEventFlagRootChanged
                    | kFSEventStreamEventFlagEventIdsWrapped
            )
            for idx in 0..<numEvents {
                if (eventFlags[idx] & rescanMask) != 0 {
                    rescanAll = true
                    break
                }
            }
            Task { @MainActor in
                watcher.handleFSEvents(paths: cfPaths, rescanAll: rescanAll)
            }
        }

        guard let created = FSEventStreamCreate(
            nil,
            callback,
            &context,
            nextDirs as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.15,
            FSEventStreamCreateFlags(flags)
        ) else {
            watchedDirectories = []
            return
        }
        FSEventStreamSetDispatchQueue(created, Self.eventQueue)
        if FSEventStreamStart(created) {
            stream = created
        } else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            watchedDirectories = []
        }
    }

    private func stopStream() {
        guard let existing = stream else { return }
        stream = nil
        FSEventStreamStop(existing)
        FSEventStreamInvalidate(existing)
        FSEventStreamRelease(existing)
    }

    private func handleFSEvents(paths: [String], rescanAll: Bool) {
        if rescanAll {
            for id in Array(entries.keys) {
                scheduleTabCheck(id: id, delayMs: 120)
            }
            return
        }
        guard !paths.isEmpty else { return }
        let normalizedEvents = Set(paths.map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        })
        for (id, entry) in entries {
            if normalizedEvents.contains(entry.standardizedPath) || normalizedEvents.contains(entry.parentDirectory) {
                scheduleTabCheck(id: id, delayMs: 120)
            }
        }
    }

    private func scheduleTabCheck(id: UUID, delayMs: UInt64) {
        pendingDebounceTasks[id]?.cancel()
        pendingDebounceTasks[id] = Task { @MainActor [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled, let self else { return }
            self.pendingDebounceTasks.removeValue(forKey: id)
            self.entries[id]?.onChange()
        }
    }
}

/// Multi-tab Winc workspace state manager.
///
/// Designed to be completely host-agnostic so it can run inside `FilePreviewController`'s
/// floating window today and embed inside a terminal pane or tab tomorrow.
@MainActor
final class WincWorkspaceController: ObservableObject {
    @Published private(set) var tabs: [WincWorkspaceTab] = []
    @Published var isWindowActive: Bool = true
    @Published var isFullScreen: Bool = false
    @Published var isReviewInspectorVisible: Bool = false
    @Published var activeTabID: UUID? {
        didSet {
            if let tab = activeTab {
                delegate?.workspace(self, activeTitleDidChange: tab.fileName)
                if activeTabID != oldValue {
                    tab.checkDiskSync()
                }
            }
        }
    }

    func checkActiveTabDiskSync() {
        activeTab?.checkDiskSync()
    }

    weak var delegate: WincWorkspaceDelegate?

    /// Remembers user's last-chosen preview mode per preview kind across tabs.
    private var preferredModes: [WincEditorPreviewKind: WincEditorPreviewMode] = [:]

    var activeTab: WincWorkspaceTab? {
        guard let activeTabID else { return tabs.first }
        return tabs.first(where: { $0.id == activeTabID }) ?? tabs.first
    }

    /// Opens `url` in a tab, reusing and activating an existing tab if already open.
    @discardableResult
    func openTab(
        url: URL,
        kind: FilePreviewKind,
        systemOpenKind: SystemOpenKind = .auto,
        lineRange: FileLineRange? = nil
    ) -> WincWorkspaceTab {
        let standardized = url.standardizedFileURL
        if let existing = tabs.first(where: { $0.url.standardizedFileURL == standardized }) {
            activeTabID = existing.id
            existing.checkDiskSync()
            if let lineRange {
                if existing.kind == .html, !existing.showHTMLSource {
                    existing.showHTMLSource = true
                }
                existing.wincController.highlightLines(lineRange)
            }
            return existing
        }

        let initialMode: WincEditorPreviewMode? = {
            switch kind {
            case .markdown:
                let preferred = preferredModes[.markdown] ?? .preview
                return (lineRange != nil && preferred == .preview) ? .split : preferred
            case .svg:
                let preferred = preferredModes[.svg] ?? .preview
                return (lineRange != nil && preferred == .preview) ? .split : preferred
            case .code:
                let ext = url.pathExtension.lowercased()
                if ext == "csv" || ext == "tsv" {
                    let preferred = preferredModes[.table] ?? .preview
                    return (lineRange != nil && preferred == .preview) ? .split : preferred
                }
                if ext == "tex" || ext == "ltx" {
                    return preferredModes[.document] ?? .split
                }
                return nil
            default:
                return nil
            }
        }()

        let tab = WincWorkspaceTab(
            url: url,
            kind: kind,
            systemOpenKind: systemOpenKind,
            initialPreviewMode: initialMode,
            lineRange: lineRange,
            onHostAction: { [weak self] action in
                self?.handleHostAction(action)
            }
        )
        wireContextMenuHooks(for: tab)
        tabs.append(tab)
        activeTabID = tab.id
        return tab
    }

    private func wireContextMenuHooks(for tab: WincWorkspaceTab) {
        let reviewPath = tab.resolvedReviewPath.filePath
        tab.wincController.contextFilePath = reviewPath
        tab.wincController.contextAbsoluteFileURL = tab.url
        tab.wincController.contextRepositoryRoot = tab.resolvedReviewPath.repositoryRoot
        tab.wincController.isReviewInspectorVisible = { [weak self] in
            self?.isReviewInspectorVisible ?? false
        }
        tab.wincController.onAddAnnotation = { [weak self, weak tab] anchor in
            DiffReviewAnnotationPopoverController.shared.present(
                filePath: reviewPath,
                anchor: anchor,
                onSubmitted: { [weak self, weak tab] in
                    withAnimation(.easeOut(duration: 0.16)) {
                        self?.isReviewInspectorVisible = true
                    }
                    tab?.flashBanner(String(localized: "Note added"), isError: false)
                }
            )
        }
        tab.wincController.onToggleReviewInspector = { [weak self] in
            withAnimation(.easeOut(duration: 0.16)) {
                self?.isReviewInspectorVisible.toggle()
            }
        }
        tab.wincController.onFindRequested = { [weak tab] in
            tab?.openFind()
        }
        tab.wincController.onReplaceRequested = { [weak tab] in
            tab?.openReplace()
        }
        tab.wincController.onGoToLineRequested = { [weak tab] in
            tab?.openGoToLine()
        }
        tab.wincController.onOutlineRequested = { [weak tab] in
            tab?.openOutline()
        }
        tab.wincController.onFormatDocumentRequested = { [weak tab] in
            tab?.formatDocument()
        }
        tab.wincController.onToggleWordWrapRequested = { [weak tab] in
            tab?.toggleWordWrap()
        }
        tab.wincController.onToggleBlameRequested = { [weak tab] in
            tab?.toggleBlameGutter()
        }
        tab.wincController.onBlameCommitClicked = { [weak tab] info in
            tab?.inspectedBlameCommit = info
        }
        tab.wincController.onCopiedLineReference = { [weak tab] _ in
            tab?.flashBanner(String(localized: "Copied"), isError: false)
        }
        tab.wincController.onReloadFromDisk = { [weak tab] in
            tab?.reloadFromDisk()
        }
        tab.wincController.onOpenWithSystemApp = { [weak self, weak tab] in
            guard let self, let tab else { return }
            guard tab.confirmDiscardOrSaveIfDirty() else { return }
            self.delegate?.workspace(self, openWithSystemApp: tab.url, systemOpenKind: tab.systemOpenKind)
        }
        tab.wincController.onSentSelectionToAgent = { [weak tab] message, isError in
            tab?.flashBanner(message, isError: isError)
        }
    }

    func presentInlineAnnotationForActiveTab() {
        guard let tab = activeTab,
              tab.supportsReviewAnnotations,
              let anchor = tab.wincController.makeAnnotationAnchor(at: nil) else {
            return
        }
        DiffReviewAnnotationPopoverController.shared.present(
            filePath: tab.resolvedReviewPath.filePath,
            anchor: anchor,
            onSubmitted: { [weak self, weak tab] in
                withAnimation(.easeOut(duration: 0.16)) {
                    self?.isReviewInspectorVisible = true
                }
                tab?.flashBanner(String(localized: "Note added"), isError: false)
            }
        )
    }

    func selectTab(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        activeTabID = id
    }

    func selectTab(at index: Int) {
        guard index >= 0 && index < tabs.count else { return }
        activeTabID = tabs[index].id
    }

    func selectRelativeTab(delta: Int) {
        guard tabs.count > 1,
              let current = activeTab,
              let idx = tabs.firstIndex(where: { $0.id == current.id }) else { return }
        let next = (idx + delta + tabs.count) % tabs.count
        activeTabID = tabs[next].id
    }

    func setPreviewMode(_ mode: WincEditorPreviewMode, for tab: WincWorkspaceTab) {
        let ctrl = tab.wincController
        ctrl.setPreviewMode(mode)
        if tab.searchController.isPresented && tab.usesNativeWinc {
            tab.refreshWincSearchResult()
        }
        let pKind = ctrl.snapshot.previewKind
        if pKind != .none {
            preferredModes[pKind] = mode
        }
    }

    func cyclePreviewMode(for tab: WincWorkspaceTab) {
        if tab.kind == .html {
            tab.showHTMLSource.toggle()
            return
        }
        let ctrl = tab.wincController
        guard ctrl.snapshot.canPreview, ctrl.snapshot.canEditSource else {
            return
        }
        let next: WincEditorPreviewMode = switch ctrl.snapshot.previewMode {
        case .preview: .split
        case .split: .source
        case .source: .preview
        }
        setPreviewMode(next, for: tab)
    }

    /// Closes a tab after prompting if unsaved edits exist.
    /// If the last tab closes, requests the host to close the workspace window.
    /// Returns `true` if the tab was actually closed.
    @discardableResult
    func closeTab(_ id: UUID) -> Bool {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return false }
        let tab = tabs[idx]
        guard tab.confirmDiscardOrSaveIfDirty() else { return false }
        DiffReviewAnnotationPopoverController.shared.dismiss()
        tab.teardown()
        tabs.remove(at: idx)
        if tabs.isEmpty {
            activeTabID = nil
            delegate?.workspaceDidRequestCloseWindow(self)
        } else if activeTabID == id {
            let nextIdx = min(idx, tabs.count - 1)
            activeTabID = tabs[nextIdx].id
        }
        return true
    }

    func closeActiveTab() {
        guard let active = activeTab else {
            delegate?.workspaceDidRequestCloseWindow(self)
            return
        }
        closeTab(active.id)
    }

    func closeOtherTabs(keeping id: UUID) {
        let toClose = tabs.filter { $0.id != id }.map(\.id)
        for tabID in toClose {
            if !closeTab(tabID) { break }
        }
    }

    func closeTabsToRight(of id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let toClose = tabs[(idx + 1)...].map(\.id)
        for tabID in toClose {
            if !closeTab(tabID) { break }
        }
    }

    func closeAllTabs() {
        guard confirmCloseAllTabs() else { return }
        reset()
        delegate?.workspaceDidRequestCloseWindow(self)
    }

    func jumpToAnnotation(_ annotation: DiffReviewAnnotation) {
        let range = FileLineRange(startLine: annotation.startLine, endLine: annotation.endLine)
        if let existing = tabs.first(where: {
            $0.resolvedReviewPath.filePath == annotation.filePath
                || $0.url.path(percentEncoded: false) == annotation.filePath
        }) {
            activeTabID = existing.id
            existing.wincController.highlightLines(range)
            return
        }

        var candidateURL: URL?
        if annotation.filePath.hasPrefix("/") {
            let url = URL(fileURLWithPath: annotation.filePath)
            if FileManager.default.fileExists(atPath: url.path) {
                candidateURL = url
            }
        } else if let root = activeTab?.resolvedReviewPath.repositoryRoot {
            let url = URL(fileURLWithPath: root).appendingPathComponent(annotation.filePath)
            if FileManager.default.fileExists(atPath: url.path) {
                candidateURL = url
            }
        }
        if let candidateURL {
            openLocalFileFromHostAction(candidateURL, lineRange: range)
        }
    }

    func openDroppedFileURLs(_ urls: [URL]) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            for url in urls where url.isFileURL {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
                      !isDir.boolValue else { continue }
                if let kind = await FilePreviewKind.detectOffMain(for: url) {
                    if self.delegate?.workspace(
                        self,
                        didRequestOpenExternalFile: url,
                        kind: kind,
                        systemOpenKind: .auto,
                        lineRange: nil
                    ) != true {
                        self.openTab(url: url, kind: kind, systemOpenKind: .auto)
                    }
                } else {
                    self.delegate?.workspace(self, openWithSystemApp: url, systemOpenKind: .auto)
                }
            }
        }
    }

    func confirmCloseAllTabs() -> Bool {
        for tab in tabs {
            if !tab.confirmDiscardOrSaveIfDirty() {
                activeTabID = tab.id
                return false
            }
        }
        return true
    }

    func reset() {
        DiffReviewAnnotationPopoverController.shared.dismiss()
        for tab in tabs {
            tab.teardown()
        }
        tabs.removeAll()
        activeTabID = nil
    }

    func openFilePicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if let dir = activeTab?.url.deletingLastPathComponent() {
            panel.directoryURL = dir
        }
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                for url in panel.urls {
                    if let kind = await FilePreviewKind.detectOffMain(for: url) {
                        if self.delegate?.workspace(
                            self,
                            didRequestOpenExternalFile: url,
                            kind: kind,
                            systemOpenKind: .auto,
                            lineRange: nil
                        ) != true {
                            self.openTab(url: url, kind: kind, systemOpenKind: .auto)
                        }
                    } else {
                        self.delegate?.workspace(self, openWithSystemApp: url, systemOpenKind: .auto)
                    }
                }
            }
        }
    }

    func openActiveWithSystemApp() {
        guard let tab = activeTab else { return }
        guard tab.confirmDiscardOrSaveIfDirty() else { return }
        tab.audioController?.pause()
        delegate?.workspace(self, openWithSystemApp: tab.url, systemOpenKind: tab.systemOpenKind)
    }

    func openPreviewSettingsForActiveTab() {
        guard let tab = activeTab else { return }
        delegate?.workspace(self, openPreviewSettingsFor: tab.url)
    }

    private func handleHostAction(_ action: WincEditorHostAction) {
        switch action {
        case .openURL(let raw):
            if let url = URL(string: raw), url.isFileURL {
                let target = UntrustedURL(raw)
                if case .allow(let resolved) = target.decision {
                    openLocalFileFromHostAction(resolved, lineRange: target.lineRange)
                }
            } else if let url = URL(string: raw) {
                NSWorkspace.shared.open(url)
            }
        case .openFile(let rawPath):
            let resolvedPath: String
            let lineRange: FileLineRange?
            if !FileManager.default.fileExists(atPath: rawPath),
               let extracted = FileLineRange.extractFromPath(rawPath) {
                resolvedPath = extracted.path
                lineRange = extracted.lineRange
            } else {
                resolvedPath = rawPath
                lineRange = nil
            }
            let url = URL(fileURLWithPath: resolvedPath).standardizedFileURL
            openLocalFileFromHostAction(url, lineRange: lineRange)
        case .copiedText(let text):
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            activeTab?.flashBanner(String(localized: "Copied"), isError: false)
        }
    }

    private func openLocalFileFromHostAction(_ url: URL, lineRange: FileLineRange?) {
        Task {
            if let kind = await FilePreviewKind.detectOffMain(for: url) {
                if self.delegate?.workspace(
                    self,
                    didRequestOpenExternalFile: url,
                    kind: kind,
                    systemOpenKind: .auto,
                    lineRange: lineRange
                ) != true {
                    self.openTab(
                        url: url,
                        kind: kind,
                        systemOpenKind: .auto,
                        lineRange: lineRange
                    )
                }
            } else {
                self.delegate?.workspace(self, openWithSystemApp: url, systemOpenKind: .auto)
            }
        }
    }

    /// Handles workspace-scoped keyboard shortcuts (tab switching, Find, zoom, Esc).
    /// Returns `true` when the event was consumed.
    func handleKeyEvent(_ event: NSEvent, in window: NSWindow?, chromeMode: WincWorkspaceChromeMode) -> Bool {
        guard let tab = activeTab else { return false }

        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased()

        // Tab navigation & management shortcuts (only in floating multi-tab window;
        // embedded mode delegates Cmd+W and Cmd+Shift+[/] to EmbeddedToolTabManager).
        if chromeMode == .floatingWindow, mods == .command, chars == "w" {
            closeActiveTab()
            return true
        }
        if mods == .command, chars == "o" {
            openFilePicker()
            return true
        }
        if mods == .command, chars == "r" {
            tab.reloadFromDisk()
            return true
        }
        if chromeMode == .floatingWindow, mods == [.command, .shift], chars == "[" || event.keyCode == 33 {
            selectRelativeTab(delta: -1)
            return true
        }
        if chromeMode == .floatingWindow, mods == [.command, .shift], chars == "]" || event.keyCode == 30 {
            selectRelativeTab(delta: 1)
            return true
        }
        if mods == [.command, .shift], chars == "v" {
            cyclePreviewMode(for: tab)
            return true
        }
        if mods == [.command, .shift], chars == "c" {
            if tab.supportsReviewAnnotations {
                presentInlineAnnotationForActiveTab()
                return true
            }
        }
        if mods == [.command, .option], chars == "f" {
            if tab.canShowSourceControls {
                tab.openReplace()
                return true
            }
        }
        if mods == [.command, .shift], chars == "o" {
            if tab.canShowSourceControls {
                tab.openOutline()
                return true
            }
        }
        if mods == .control, chars == "g" {
            if tab.canShowSourceControls {
                tab.openGoToLine()
                return true
            }
        }
        if mods == .option, event.keyCode == 6 { // Option+Z -> Word Wrap
            if tab.canShowSourceControls {
                tab.toggleWordWrap()
                return true
            }
        }
        if mods == [.option, .shift], event.keyCode == 3 { // Option+Shift+F -> Format Document
            if tab.canFormatDocument {
                tab.formatDocument()
                return true
            }
        }
        if mods == [.control, .option], event.keyCode == 11 { // Control+Option+B -> Git Blame
            if tab.canShowSourceControls {
                tab.toggleBlameGutter()
                return true
            }
        }
        if chromeMode == .floatingWindow,
           mods == .command, let ch = chars, let digit = Int(ch), digit >= 1, digit <= 9 {
            selectTab(at: digit - 1)
            return true
        }

        // Playback shortcuts for native Audio previews (when no text input is focused).
        if tab.kind == .audio,
           let audio = tab.audioController,
           !(window?.firstResponder is NSTextView) {
            if mods.isEmpty && event.keyCode == 49 {
                audio.togglePlayPause()
                return true
            }
            if (mods.isEmpty || mods == .shift) && event.keyCode == 123 {
                audio.seek(by: mods == .shift ? -15 : -5)
                return true
            }
            if (mods.isEmpty || mods == .shift) && event.keyCode == 124 {
                audio.seek(by: mods == .shift ? 15 : 5)
                return true
            }
            if mods.isEmpty && event.keyCode == 126 {
                audio.adjustVolume(by: 0.1)
                return true
            }
            if mods.isEmpty && event.keyCode == 125 {
                audio.adjustVolume(by: -0.1)
                return true
            }
            if mods.isEmpty && chars == "m" {
                audio.toggleMute()
                return true
            }
            if mods.isEmpty && (chars == "[" || event.keyCode == 33) {
                audio.stepPlaybackRate(delta: -1)
                return true
            }
            if mods.isEmpty && (chars == "]" || event.keyCode == 30) {
                audio.stepPlaybackRate(delta: 1)
                return true
            }
            if mods.isEmpty && chars == "0" {
                audio.restart()
                return true
            }
        }

        // Zoom shortcuts for native Winc Image / SVG / PDF previews.
        let ctrl = tab.wincController
        if ctrl.snapshot.previewKind.supportsZoom,
           ctrl.snapshot.previewMode != .source,
           mods == .command || mods == [.command, .shift] {
            if chars == "=" || chars == "+" || event.keyCode == 24 || event.keyCode == 69 {
                ctrl.zoomBy(1.2)
                return true
            }
            if chars == "-" || event.keyCode == 27 || event.keyCode == 78 {
                ctrl.zoomBy(1.0 / 1.2)
                return true
            }
            if chars == "0" || event.keyCode == 29 || event.keyCode == 82 {
                ctrl.zoomFit()
                return true
            }
            if chars == "1" || event.keyCode == 18 || event.keyCode == 83 {
                ctrl.zoomActual()
                return true
            }
        }

        if StandardTextEditingShortcuts.route(event, in: window)
            || FilePreviewKeyboardRouting.routeCopy(event) {
            return true
        }

        // Allow Cmd+C to copy active Image/SVG previews even before the user
        // clicks inside the canvas to focus WincEditorNSView.
        if StandardTextEditingShortcuts.action(for: event) == .copy,
           !(window?.firstResponder is NSText),
           tab.wincController.shouldCopyPreviewImageOnCommandC,
           tab.wincController.copyPreviewImage() {
            return true
        }

        // Shift+Return inside the Find bar jumps to the previous match.
        if tab.supportsSearch,
           tab.searchController.isPresented,
           tab.searchController.isFieldFocused,
           mods == .shift,
           event.keyCode == 36 || event.keyCode == 76 {
            let hasMarked = (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() ?? false
            if !hasMarked {
                if tab.usesNativeWinc {
                    tab.stepWincSearch(backwards: true)
                } else {
                    tab.searchController.selectPreviousMatch()
                }
                return true
            }
        }

        // Find shortcuts (Cmd+F / Cmd+G / Shift+Cmd+G / Option+Cmd+C/W/R).
        if tab.supportsSearch,
           let findShortcut = FilePreviewKeyboardRouting.findAction(for: event) {
            let search = tab.searchController
            switch findShortcut {
            case .open:
                tab.openFind()
                return true
            case .nextMatch:
                guard search.isPresented else { break }
                if tab.usesNativeWinc {
                    tab.stepWincSearch(backwards: false)
                } else {
                    search.selectNextMatch()
                }
                return true
            case .previousMatch:
                guard search.isPresented else { break }
                if tab.usesNativeWinc {
                    tab.stepWincSearch(backwards: true)
                } else {
                    search.selectPreviousMatch()
                }
                return true
            case .toggleMatchCase:
                guard search.isPresented else { break }
                search.toggleMatchCase()
                if tab.usesNativeWinc { tab.syncWincSearch() }
                return true
            case .toggleMatchWholeWord:
                guard search.isPresented else { break }
                search.toggleMatchWholeWord()
                if tab.usesNativeWinc { tab.syncWincSearch() }
                return true
            case .toggleRegularExpression:
                guard search.isPresented else { break }
                search.toggleRegularExpression()
                if tab.usesNativeWinc { tab.syncWincSearch() }
                return true
            case .toggleFindInSelection:
                guard search.isPresented else { break }
                search.toggleFindInSelection()
                return true
            }
        }

        // Plain Escape: close Find -> clear selection -> close floating window.
        guard EscapeClosableWindow.shouldDismiss(for: event) else { return false }
        if let textInput = window?.firstResponder as? NSTextInputClient,
           textInput.hasMarkedText() {
            return false
        }
        if tab.inspectedBlameCommit != nil {
            tab.inspectedBlameCommit = nil
            return true
        }
        if tab.isGoToLinePresented {
            tab.isGoToLinePresented = false
            return true
        }
        if tab.isOutlinePresented {
            tab.isOutlinePresented = false
            return true
        }
        if tab.searchController.isPresented {
            tab.searchController.close()
            tab.isReplaceExpanded = false
            if tab.usesNativeWinc { tab.syncWincSearch() }
            return true
        }
        if let wincView = window?.firstResponder as? WincEditorNSView,
           (wincView.controller?.snapshot.hasSelection == true
               || (wincView.controller?.snapshot.cursorCount ?? 1) > 1) {
            return false
        }
        if window?.firstResponder is EscapeConsumingTextView {
            return false
        }
        if chromeMode == .floatingWindow {
            if confirmCloseAllTabs() {
                delegate?.workspaceDidRequestCloseWindow(self)
            }
            return true
        }
        return false
    }
}

// MARK: - SwiftUI Multi-Tab Winc Workspace View

struct WincWorkspaceView: View {
    @ObservedObject var workspace: WincWorkspaceController
    let chromeMode: WincWorkspaceChromeMode

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared

    private var palette: WincChromePalette {
        WincChromePalette.forScheme(colorScheme)
    }

    var body: some View {
        VStack(spacing: 0) {
            WincWorkspaceTabBarView(workspace: workspace, chromeMode: chromeMode)
            Rectangle()
                .fill(palette.border)
                .frame(height: 1)
            if let activeTab = workspace.activeTab {
                HStack(spacing: 0) {
                    WincWorkspaceTabBodyView(
                        tab: activeTab,
                        workspace: workspace,
                        palette: palette
                    )
                    .id(activeTab.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if workspace.isReviewInspectorVisible && activeTab.supportsReviewAnnotations {
                        Divider()
                        DiffReviewAnnotationsInspectorView(
                            repositoryRoot: activeTab.resolvedReviewPath.repositoryRoot,
                            selectedFilePath: activeTab.resolvedReviewPath.filePath,
                            currentCursorLine: Int(max(1, activeTab.wincController.snapshot.cursorLine)),
                            currentAnchorProvider: { activeTab.wincController.resolveCurrentLineRange() },
                            onJumpToAnnotation: { annotation in
                                workspace.jumpToAnnotation(annotation)
                            }
                        )
                        .frame(width: 300)
                    }
                }
            } else {
                palette.surfaceBg
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(palette.surfaceBg)
        .ignoresSafeArea(.container, edges: .top)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .floatingBubbleHost(
            scope: .codeOrDiffPreview,
            isEligible: workspace.activeTab?.supportsReviewAnnotations == true,
            onTriggerEntry: { bubbleID in
                if bubbleID == FloatingBubbleID.inlineReviewAnnotation {
                    workspace.isReviewInspectorVisible = true
                }
            }
        )
        .onChange(of: workspace.isReviewInspectorVisible) { _, visible in
            if visible {
                FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.inlineReviewAnnotation)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard !providers.isEmpty else { return false }
            let group = DispatchGroup()
            var urls: [URL] = []
            let lock = NSLock()
            for provider in providers {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    let resolved: URL?
                    if let data = item as? Data {
                        resolved = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let url = item as? URL {
                        resolved = url
                    } else {
                        resolved = nil
                    }
                    if let resolved {
                        lock.lock()
                        urls.append(resolved)
                        lock.unlock()
                    }
                }
            }
            group.notify(queue: .main) {
                workspace.openDroppedFileURLs(urls)
            }
            return true
        }
    }
}

/// Self-rendered macOS traffic light window controls (Close / Minimize / Fullscreen)
/// so the unified Winc tab bar renders identically in windowed and full-screen modes
/// with zero `NSTitlebarContainerView` / `NSToolbarView` hit-testing interference.
private struct WincTrafficLightsView: View {
    let isWindowActive: Bool
    let isFullScreen: Bool
    let isDark: Bool
    let onClose: () -> Void
    let onMinimize: () -> Void
    let onZoom: (_ optionPressed: Bool) -> Void

    @State private var isHovered = false

    private var inactiveFill: Color {
        isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.14)
    }

    var body: some View {
        HStack(spacing: 8) {
            dot(
                activeColor: Color(red: 1.0, green: 0.373, blue: 0.341),
                symbol: "xmark",
                enabled: true,
                help: String(localized: "Close Window (Esc)")
            ) {
                onClose()
            }

            dot(
                activeColor: Color(red: 0.996, green: 0.737, blue: 0.180),
                symbol: "minus",
                enabled: !isFullScreen,
                help: ShortcutTooltipFormatter.tooltip(String(localized: "Minimize"), shortcut: "⌘M")
            ) {
                if !isFullScreen {
                    onMinimize()
                }
            }

            dot(
                activeColor: Color(red: 0.157, green: 0.784, blue: 0.251),
                symbol: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                enabled: true,
                help: ShortcutTooltipFormatter.tooltip(
                    isFullScreen ? String(localized: "Exit Full Screen") : String(localized: "Enter Full Screen"),
                    shortcut: "⌃⌘F"
                )
            ) {
                let optionPressed = NSEvent.modifierFlags.contains(.option)
                onZoom(optionPressed)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }

    private func dot(
        activeColor: Color,
        symbol: String,
        enabled: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        let fill: Color = (!enabled || (!isWindowActive && !isHovered)) ? inactiveFill : activeColor
        return Button(action: action) {
            ZStack {
                Circle()
                    .fill(fill)
                    .frame(width: 12, height: 12)
                    .overlay(
                        Circle()
                            .stroke(Color.black.opacity(isDark ? 0.25 : 0.12), lineWidth: 0.5)
                    )
                if isHovered && enabled {
                    Image(systemName: symbol)
                        .font(.system(size: 6.5, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.62))
                }
            }
            .frame(width: 12, height: 12)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(help)
    }
}

/// Pure layout engine ported from upstream Winc (`top_bar.rs` + `tab_names.rs`).
///
/// Computes exact per-tab widths so:
/// - Full filenames are shown without artificial truncation whenever the tab strip has room.
/// - Every tab reserves a fixed 16x16 right slot for its close button / modified dot,
///   so hovering, switching tabs, or editing never causes width jitter.
/// - Duplicate filenames display the shortest distinguishing parent folder suffix.
/// - Mouse-closing a tab locks the next tab to the closed width while the cursor stays
///   in the strip, keeping the close button directly under the pointer.
struct WincTabBarLayout: Equatable, Sendable {
    static let tabHeight: CGFloat = 26
    static let tabGap: CGFloat = 4
    static let tabCornerRadius: CGFloat = 8
    static let tabMinWidth: CGFloat = 80
    static let tabMaxFallbackWidth: CGFloat = 180
    static let tabFadeWidth: CGFloat = 24
    static let tabDividerHeight: CGFloat = 14
    static let closeSlotSize: CGFloat = 16
    static let overflowButtonWidth: CGFloat = 26
    static let overflowButtonGap: CGFloat = 4
    static let minFloatingDragWidth: CGFloat = 32
    static let tabLeftPadding: CGFloat = 10
    static let tabRightPadding: CGFloat = 6
    static let iconWidth: CGFloat = 13
    static let iconGap: CGFloat = 6
    static let closeGap: CGFloat = 6
    static let folderGap: CGFloat = 6
    static let folderShare: CGFloat = 0.4
    /// Fixed horizontal chrome inside a tab: left pad + icon + gaps + fixed 16pt close slot + right pad.
    static let tabChromeWidth: CGFloat =
        tabLeftPadding + iconWidth + iconGap + closeGap + closeSlotSize + tabRightPadding

    struct WidthLock: Equatable, Sendable {
        let index: Int
        let width: CGFloat
    }

    let widths: [CGFloat]
    let totalWidth: CGFloat
    let isOverflowing: Bool
    let scrollViewportWidth: CGFloat

    /// Returns a distinguishing parent folder suffix for tabs that share the same filename,
    /// mirroring upstream Winc's `distinct_folder` (`tab_names.rs`).
    static func distinctFolders(for urls: [URL]) -> [String?] {
        var counts: [String: Int] = [:]
        counts.reserveCapacity(urls.count)
        for url in urls {
            counts[url.lastPathComponent, default: 0] += 1
        }
        return urls.enumerated().map { idx, url in
            let name = url.lastPathComponent
            guard (counts[name] ?? 0) > 1 else { return nil }
            let mine = parentComponents(of: url)
            guard !mine.isEmpty else { return nil }
            let others = urls.enumerated().compactMap { otherIdx, otherURL -> [String]? in
                guard otherIdx != idx, otherURL.lastPathComponent == name else { return nil }
                return parentComponents(of: otherURL)
            }
            for depth in 1...mine.count {
                let candidate = mine.suffix(depth).joined(separator: "/")
                let collides = others.contains { other in
                    other.suffix(depth).joined(separator: "/") == candidate
                }
                if !collides {
                    return candidate
                }
            }
            return mine.joined(separator: "/")
        }
    }

    private static func parentComponents(of url: URL) -> [String] {
        let parent = url.standardizedFileURL.deletingLastPathComponent()
        return parent.pathComponents.filter { $0 != "/" && !$0.isEmpty }
    }

    /// Measures text width using `.medium` weight for filenames so active/inactive weight
    /// changes never alter tab geometry. Adds a 2pt cushion to match SwiftUI text tracking.
    static func measureTitleWidth(_ text: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        return ceil((text as NSString).size(withAttributes: [.font: font]).width) + 2
    }

    static func measureFolderWidth(_ text: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 11, weight: .regular)
        return ceil((text as NSString).size(withAttributes: [.font: font]).width) + 2
    }

    static func compute(
        titleWidths: [CGFloat],
        folderWidths: [CGFloat?],
        availableWidth: CGFloat,
        widthLock: WidthLock? = nil
    ) -> WincTabBarLayout {
        guard !titleWidths.isEmpty else {
            return WincTabBarLayout(
                widths: [],
                totalWidth: 0,
                isOverflowing: false,
                scrollViewportWidth: 0
            )
        }
        let clampedAvailable = max(availableWidth, tabMinWidth)
        let overflowReserve = titleWidths.count > 1 ? (overflowButtonWidth + overflowButtonGap) : 0
        let widest = max(tabMaxFallbackWidth, floor(clampedAvailable - overflowReserve))

        let widths: [CGFloat] = titleWidths.enumerated().map { idx, titleW in
            if let lock = widthLock, lock.index == idx {
                return min(max(lock.width, tabMinWidth), widest)
            }
            let folderW = idx < folderWidths.count ? (folderWidths[idx] ?? 0) : 0
            let textW = titleW + (folderW > 0 ? folderGap + folderW : 0)
            let natural = ceil(tabChromeWidth + textW)
            return min(max(natural, tabMinWidth), widest)
        }

        let gaps = tabGap * CGFloat(max(0, widths.count - 1))
        let totalWidth = widths.reduce(0, +) + gaps
        let isOverflowing = totalWidth > clampedAvailable + 0.5
        let scrollViewportWidth = isOverflowing
            ? max(clampedAvailable - overflowButtonWidth - overflowButtonGap, tabMinWidth)
            : totalWidth

        return WincTabBarLayout(
            widths: widths,
            totalWidth: totalWidth,
            isOverflowing: isOverflowing,
            scrollViewportWidth: scrollViewportWidth
        )
    }

    static func compute(
        urls: [URL],
        availableWidth: CGFloat,
        widthLock: WidthLock? = nil
    ) -> (layout: WincTabBarLayout, folders: [String?]) {
        let folders = distinctFolders(for: urls)
        let titleWidths = urls.map { measureTitleWidth($0.lastPathComponent) }
        let folderWidths = folders.map { $0.map(measureFolderWidth) }
        let layout = compute(
            titleWidths: titleWidths,
            folderWidths: folderWidths,
            availableWidth: availableWidth,
            widthLock: widthLock
        )
        return (layout, folders)
    }
}

private struct WincTabScrollOffsetKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Reusable Winc-styled multi-tab header bar.
///
/// Self-rendered directly inside `WincWorkspaceView` for both `.floatingWindow`
/// (with custom macOS traffic lights + drag region) and `.embeddedInTerminal`
/// (clean tab bar without window controls).
struct WincWorkspaceTabBarView: View {
    @ObservedObject var workspace: WincWorkspaceController
    let chromeMode: WincWorkspaceChromeMode

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared

    private var palette: WincChromePalette {
        WincChromePalette.forScheme(colorScheme)
    }

    var body: some View {
        HStack(spacing: 0) {
            if chromeMode == .floatingWindow {
                WincTrafficLightsView(
                    isWindowActive: workspace.isWindowActive,
                    isFullScreen: workspace.isFullScreen,
                    isDark: palette.isDark,
                    onClose: {
                        if workspace.confirmCloseAllTabs() {
                            workspace.delegate?.workspaceDidRequestCloseWindow(workspace)
                        }
                    },
                    onMinimize: {
                        workspace.delegate?.workspaceDidRequestMinimizeWindow(workspace)
                    },
                    onZoom: { optionPressed in
                        workspace.delegate?.workspaceDidRequestToggleFullScreen(
                            workspace,
                            zoomInstead: optionPressed
                        )
                    }
                )
                .fixedSize(horizontal: true, vertical: false)
                .padding(.leading, 14)
                .padding(.trailing, 14)
            }

            if chromeMode == .floatingWindow {
                // Tab strip + overflow dropdown + remaining window drag region.
                // Uses a single GeometryReader so tabs always get full available width
                // instead of splitting space 50/50 with the drag region.
                WincTabStripHost(
                    workspace: workspace,
                    chromeMode: chromeMode,
                    palette: palette
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let tab = workspace.activeTab {
                // Embedded inside a terminal top tab: avoid rendering a duplicate
                // tab strip and instead surface the file path breadcrumb for context.
                WincEmbeddedBreadcrumbView(
                    tab: tab,
                    workspace: workspace,
                    palette: palette
                )
                .padding(.leading, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }

            // Right-side Winc mode & utility toolbar (completely free of drag overlays).
            if let tab = workspace.activeTab {
                WincWorkspaceTrailingToolbar(
                    tab: tab,
                    workspace: workspace,
                    chromeMode: chromeMode,
                    palette: palette
                )
                .fixedSize(horizontal: true, vertical: false)
                .padding(.leading, 6)
                .padding(.trailing, 12)
            }
        }
        .frame(height: chromeMode == .floatingWindow ? 40 : 34)
        .background(chromeMode == .floatingWindow ? palette.frameBg : palette.surfaceBg)
    }
}

private struct WincEmbeddedBreadcrumbView: View {
    @ObservedObject var tab: WincWorkspaceTab
    @ObservedObject var workspace: WincWorkspaceController
    let palette: WincChromePalette

    private var abbreviatedPath: String {
        let full = tab.url.path(percentEncoded: false)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if full == home { return "~" }
        if full.hasPrefix(home + "/") {
            return "~/" + full.dropFirst(home.count + 1)
        }
        return full
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: tab.tabIconName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.textMuted)

            Text(abbreviatedPath)
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(palette.textMuted)
                .lineLimit(1)
                .truncationMode(.head)

            if tab.isDirty {
                Circle()
                    .fill(palette.accent)
                    .frame(width: 6, height: 6)
                    .help(String(localized: "Unsaved changes"))
            }
        }
        .contentShape(Rectangle())
        .help(tab.url.path(percentEncoded: false))
        .contextMenu {
            Button(String(localized: "Copy File Path")) {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(tab.url.path(percentEncoded: false), forType: .string)
                tab.flashBanner(String(localized: "Copied"), isError: false)
            }
            Button(String(localized: "Reveal in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([tab.url])
            }
            Button(String(localized: "Open with System App")) {
                workspace.openActiveWithSystemApp()
            }
            Divider()
            Button(String(localized: "Reload from Disk")) {
                tab.reloadFromDisk()
            }
        }
    }
}

private struct WincTabStripHost: View {
    @ObservedObject var workspace: WincWorkspaceController
    let chromeMode: WincWorkspaceChromeMode
    let palette: WincChromePalette

    @State private var hoveredTabID: UUID? = nil
    @State private var widthLock: WincTabBarLayout.WidthLock? = nil
    @State private var scrollOffset: CGFloat = 0
    @State private var previousTabCount: Int = 0
    @State private var isOverflowButtonHovered = false

    private static let scrollSpaceName = "WincTabStripScrollSpace"

    private var minDragWidth: CGFloat {
        chromeMode == .floatingWindow ? WincTabBarLayout.minFloatingDragWidth : 8
    }

    var body: some View {
        GeometryReader { proxy in
            let availableStripWidth = max(proxy.size.width - minDragWidth, WincTabBarLayout.tabMinWidth)
            let computed = WincTabBarLayout.compute(
                urls: workspace.tabs.map(\.url),
                availableWidth: availableStripWidth,
                widthLock: widthLock
            )
            let layout = computed.layout
            let folders = computed.folders

            HStack(spacing: 0) {
                if layout.isOverflowing {
                    overflowingTabStrip(layout: layout, folders: folders)
                    overflowTabsMenuButton(folders: folders)
                        .padding(.leading, WincTabBarLayout.overflowButtonGap)
                } else {
                    tabRow(layout: layout, folders: folders)
                }

                // Remaining horizontal gap stays draggable for the floating window.
                if chromeMode == .floatingWindow {
                    WindowTitleBarArea()
                        .frame(minWidth: minDragWidth, maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Spacer(minLength: 0)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
            .onChange(of: Int(proxy.size.width.rounded())) { _, _ in
                widthLock = nil
            }
        }
        .onHover { inside in
            if !inside {
                hoveredTabID = nil
                widthLock = nil
            }
        }
        .onChange(of: workspace.tabs.count) { _, newCount in
            if newCount >= previousTabCount {
                widthLock = nil
            }
            previousTabCount = newCount
        }
        .onAppear {
            previousTabCount = workspace.tabs.count
        }
    }

    private func overflowingTabStrip(
        layout: WincTabBarLayout,
        folders: [String?]
    ) -> some View {
        let maxScroll = max(0, layout.totalWidth - layout.scrollViewportWidth)
        let leftFade = min(1, max(0, scrollOffset) / WincTabBarLayout.tabFadeWidth)
        let rightFade = min(1, max(0, maxScroll - scrollOffset) / WincTabBarLayout.tabFadeWidth)

        return ScrollViewReader { scrollProxy in
            ScrollView(.horizontal, showsIndicators: false) {
                tabRow(layout: layout, folders: folders)
                    .background(
                        GeometryReader { contentProxy in
                            Color.clear.preference(
                                key: WincTabScrollOffsetKey.self,
                                value: -contentProxy.frame(in: .named(Self.scrollSpaceName)).minX
                            )
                        }
                    )
            }
            .coordinateSpace(name: Self.scrollSpaceName)
            .onPreferenceChange(WincTabScrollOffsetKey.self) { offset in
                scrollOffset = max(0, offset)
            }
            .onAppear {
                revealActiveTab(using: scrollProxy, animated: false)
            }
            .onChange(of: workspace.activeTabID) { _, _ in
                revealActiveTab(using: scrollProxy, animated: true)
            }
            .onChange(of: workspace.tabs.count) { _, _ in
                revealActiveTab(using: scrollProxy, animated: true)
            }
        }
        .frame(width: layout.scrollViewportWidth, height: 40)
        .overlay(alignment: .leading) {
            if leftFade > 0.01 {
                LinearGradient(
                    colors: [palette.frameBg, palette.frameBg.opacity(0)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: WincTabBarLayout.tabFadeWidth, height: WincTabBarLayout.tabHeight)
                .opacity(leftFade)
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .trailing) {
            if rightFade > 0.01 {
                LinearGradient(
                    colors: [palette.frameBg.opacity(0), palette.frameBg],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: WincTabBarLayout.tabFadeWidth, height: WincTabBarLayout.tabHeight)
                .opacity(rightFade)
                .allowsHitTesting(false)
            }
        }
    }

    private func revealActiveTab(using scrollProxy: ScrollViewProxy, animated: Bool) {
        guard let targetID = workspace.activeTab?.id else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.16)) {
                scrollProxy.scrollTo(targetID, anchor: .center)
            }
        } else {
            scrollProxy.scrollTo(targetID, anchor: .center)
        }
    }

    private func tabRow(
        layout: WincTabBarLayout,
        folders: [String?]
    ) -> some View {
        let tabs = workspace.tabs
        let activeID = workspace.activeTab?.id
        let isPlain: (Int) -> Bool = { idx in
            guard idx >= 0 && idx < tabs.count else { return false }
            let id = tabs[idx].id
            return id != activeID && id != hoveredTabID
        }

        return HStack(spacing: 0) {
            ForEach(Array(tabs.enumerated()), id: \.element.id) { idx, tab in
                if idx > 0 {
                    // Winc-style vertical divider centered in the 4pt gap between plain tabs.
                    ZStack {
                        if isPlain(idx - 1) && isPlain(idx) {
                            Rectangle()
                                .fill(palette.tabDivider)
                                .frame(width: 1, height: WincTabBarLayout.tabDividerHeight)
                        }
                    }
                    .frame(width: WincTabBarLayout.tabGap, height: WincTabBarLayout.tabHeight)
                }

                let tabWidth = idx < layout.widths.count
                    ? layout.widths[idx]
                    : WincTabBarLayout.tabMinWidth
                let folder = idx < folders.count ? folders[idx] : nil

                WincWorkspaceTabItemView(
                    tab: tab,
                    folder: folder,
                    width: tabWidth,
                    isActive: tab.id == activeID,
                    isHovered: tab.id == hoveredTabID,
                    hasOtherTabs: tabs.count > 1,
                    hasTabsToRight: idx < tabs.count - 1,
                    palette: palette,
                    onHoverChanged: { hovering in
                        if hovering {
                            hoveredTabID = tab.id
                        } else if hoveredTabID == tab.id {
                            hoveredTabID = nil
                        }
                    },
                    onSelect: { workspace.selectTab(tab.id) },
                    onClose: {
                        let hadTrailingTab = idx < tabs.count - 1
                        if workspace.closeTab(tab.id) {
                            widthLock = hadTrailingTab
                                ? WincTabBarLayout.WidthLock(index: idx, width: tabWidth)
                                : nil
                        }
                    },
                    onCloseOthers: { workspace.closeOtherTabs(keeping: tab.id) },
                    onCloseToRight: { workspace.closeTabsToRight(of: tab.id) },
                    onCloseAll: { workspace.closeAllTabs() },
                    onOpenWithSystemApp: {
                        guard tab.confirmDiscardOrSaveIfDirty() else { return }
                        workspace.delegate?.workspace(
                            workspace,
                            openWithSystemApp: tab.url,
                            systemOpenKind: tab.systemOpenKind
                        )
                    }
                )
                .id(tab.id)
            }
        }
        .frame(height: 40)
    }

    private func overflowTabsMenuButton(folders: [String?]) -> some View {
        let activeID = workspace.activeTab?.id
        return Menu {
            ForEach(Array(workspace.tabs.enumerated()), id: \.element.id) { idx, tab in
                let folder = idx < folders.count ? folders[idx] : nil
                let label: String = {
                    let dirtyPrefix = tab.isDirty ? "● " : ""
                    if let folder, !folder.isEmpty {
                        return "\(dirtyPrefix)\(tab.fileName) — \(folder)"
                    }
                    return "\(dirtyPrefix)\(tab.fileName)"
                }()
                Button(action: { workspace.selectTab(tab.id) }) {
                    if tab.id == activeID {
                        Label(label, systemImage: "checkmark")
                    } else {
                        Text(verbatim: label)
                    }
                }
            }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(isOverflowButtonHovered ? palette.text : palette.textMuted)
                .frame(width: WincTabBarLayout.overflowButtonWidth, height: WincTabBarLayout.tabHeight)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isOverflowButtonHovered ? palette.hoverBg : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isOverflowButtonHovered = $0 }
        .help(String(localized: "All Tabs"))
    }
}

private struct WincWorkspaceTabItemView: View {
    @ObservedObject var tab: WincWorkspaceTab
    let folder: String?
    let width: CGFloat
    let isActive: Bool
    let isHovered: Bool
    let hasOtherTabs: Bool
    let hasTabsToRight: Bool
    let palette: WincChromePalette
    let onHoverChanged: (Bool) -> Void
    let onSelect: () -> Void
    let onClose: () -> Void
    let onCloseOthers: () -> Void
    let onCloseToRight: () -> Void
    let onCloseAll: () -> Void
    let onOpenWithSystemApp: () -> Void

    @State private var isCloseHovered = false

    var body: some View {
        HStack(spacing: 0) {
            Image(systemName: tab.tabIconName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isActive ? palette.textMuted : palette.textDim)
                .frame(width: WincTabBarLayout.iconWidth)

            Spacer().frame(width: WincTabBarLayout.iconGap)

            HStack(spacing: WincTabBarLayout.folderGap) {
                Text(verbatim: tab.fileName)
                    .font(.system(size: 12, weight: isActive ? .medium : .regular))
                    .foregroundStyle(isActive ? palette.text : palette.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                if let folder, !folder.isEmpty {
                    Text(verbatim: folder)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(palette.textDim)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            Spacer().frame(width: WincTabBarLayout.closeGap)

            // Fixed 16x16 right slot (matching upstream Winc's `tab_close`):
            // - Dirty & not hovered: shows modified dot.
            // - Active or hovered: shows `×` close button with circular hover fill.
            // - Inactive, clean, not hovered: empty reserved slot so width never changes.
            ZStack {
                if tab.isDirty && !isHovered {
                    Circle()
                        .fill(palette.accent)
                        .frame(width: 6, height: 6)
                } else if isActive || isHovered {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(isCloseHovered ? palette.text : palette.textDim)
                            .frame(
                                width: WincTabBarLayout.closeSlotSize,
                                height: WincTabBarLayout.closeSlotSize
                            )
                            .background(
                                Circle()
                                    .fill(isCloseHovered ? palette.hoverBg : Color.clear)
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .onHover { isCloseHovered = $0 }
                    .help(String(localized: "Close Tab (⌘W)"))
                }
            }
            .frame(
                width: WincTabBarLayout.closeSlotSize,
                height: WincTabBarLayout.closeSlotSize
            )
        }
        .padding(.leading, WincTabBarLayout.tabLeftPadding)
        .padding(.trailing, WincTabBarLayout.tabRightPadding)
        .frame(width: width, height: WincTabBarLayout.tabHeight)
        .background(
            RoundedRectangle(cornerRadius: WincTabBarLayout.tabCornerRadius, style: .continuous)
                .fill(isActive ? palette.tabFill : (isHovered ? palette.hoverBg : Color.clear))
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering in
            if !hovering {
                isCloseHovered = false
            }
            onHoverChanged(hovering)
        }
        .help(tab.url.path(percentEncoded: false))
        .contextMenu {
            Button(action: onClose) {
                Label(String(localized: "Close Tab"), systemImage: "xmark")
            }
            if hasOtherTabs {
                Button(action: onCloseOthers) {
                    Label(String(localized: "Close Other Tabs"), systemImage: "xmark.circle")
                }
            }
            if hasTabsToRight {
                Button(action: onCloseToRight) {
                    Label(String(localized: "Close Tabs to the Right"), systemImage: "arrow.right.to.line")
                }
            }
            Button(role: .destructive, action: onCloseAll) {
                Label(String(localized: "Close All Tabs"), systemImage: "xmark.square")
            }

            Divider()

            if tab.wincController.canCopyPreviewImage {
                Button {
                    _ = tab.wincController.copyPreviewImage()
                } label: {
                    Label(String(localized: "Copy Image"), systemImage: "doc.on.doc")
                }
            }

            Button {
                let path = tab.url.path(percentEncoded: false)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
                tab.flashBanner(String(localized: "Copied"), isError: false)
            } label: {
                Label(String(localized: "Copy Path"), systemImage: "doc.on.doc")
            }

            let absPath = tab.url.path(percentEncoded: false)
            let relPath = tab.resolvedReviewPath.filePath
            if !relPath.isEmpty && relPath != absPath {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(relPath, forType: .string)
                    tab.flashBanner(String(localized: "Copied"), isError: false)
                } label: {
                    Label(String(localized: "Copy Relative Path"), systemImage: "doc.on.doc")
                }
            }

            Divider()

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([tab.url])
            } label: {
                Label(String(localized: "Reveal in Finder"), systemImage: "folder")
            }

            Button(action: onOpenWithSystemApp) {
                Label(String(localized: "Open with System App"), systemImage: "arrow.up.forward.app")
            }

            Divider()

            Button {
                tab.reloadFromDisk()
            } label: {
                Label(String(localized: "Reload from Disk"), systemImage: "arrow.clockwise")
            }
        }
    }
}

private struct WincWorkspaceTrailingToolbar: View {
    @ObservedObject var tab: WincWorkspaceTab
    @ObservedObject var workspace: WincWorkspaceController
    @ObservedObject private var annotationStore = DiffReviewAnnotationStore.shared
    let chromeMode: WincWorkspaceChromeMode
    let palette: WincChromePalette

    var body: some View {
        HStack(spacing: 6) {
            // Brief toast pill ("Saved", "Copied", etc.).
            if let banner = tab.statusBanner {
                Text(banner)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(tab.statusBannerIsError ? Color.red : palette.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule().fill(palette.pillBg)
                    )
                    .transition(.opacity)
            }

            // Zoom + page controls for Image / SVG / PDF when preview is visible.
            let ctrl = tab.wincController
            if ctrl.snapshot.previewKind.supportsZoom,
               ctrl.snapshot.previewMode != .source {
                zoomControls(ctrl: ctrl)
            }

            // Copy Image (`⌘C`) for Image and rendered SVG previews.
            if ctrl.canCopyPreviewImage {
                toolbarIconButton(
                    systemName: "doc.on.doc",
                    active: false,
                    help: ShortcutTooltipFormatter.tooltip(
                        String(localized: "Copy Image"),
                        shortcut: "⌘C"
                    )
                ) {
                    _ = ctrl.copyPreviewImage()
                }
            }

            // Format Document (`⌥⇧F`) — built-in JSON formatter + upstream Winc external formatters.
            if tab.canFormatDocument {
                toolbarIconButton(
                    systemName: tab.canFormatJSON ? "curlybraces" : "wand.and.stars",
                    active: tab.isFormatting,
                    help: tab.canFormatJSON
                        ? String(localized: "Format JSON (⌥⇧F)")
                        : String(localized: "Format Document (⌥⇧F)")
                ) {
                    tab.formatDocument()
                }
            }

            // Document Outline / Go to Symbol (`⌘⇧O`).
            if tab.canShowSourceControls {
                toolbarIconButton(
                    systemName: "list.bullet.indent",
                    active: tab.isOutlinePresented,
                    help: String(localized: "Go to Symbol (⌘⇧O)")
                ) {
                    if tab.isOutlinePresented {
                        tab.isOutlinePresented = false
                    } else {
                        tab.openOutline()
                    }
                }
            }

            // Editor View Options menu (Word Wrap, Sticky Scroll, Minimap, Folding, Go to Line).
            if tab.canShowSourceControls {
                editorOptionsMenu(ctrl: ctrl)
            }

            // Save button when modified.
            if tab.isDirty, ctrl.snapshot.canSave {
                Button(action: { _ = tab.saveWithConflictCheck() }) {
                    Text(String(localized: "Save"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(palette.accent)
                        )
                }
                .buttonStyle(.plain)
                .help(String(localized: "Save File (⌘S)"))
            }

            // Winc 3-mode switcher (`</>` Source | Split | Eye Preview) matching Winc's chrome!
            if tab.kind == .html {
                htmlModePill
            } else if ctrl.snapshot.canPreview,
                      ctrl.snapshot.canEditSource {
                wincModePill(ctrl: ctrl)
            }

            // Find toggle (`⌘F`).
            if tab.supportsSearch {
                toolbarIconButton(
                    systemName: "magnifyingglass",
                    active: tab.searchController.isPresented,
                    help: String(localized: "Find (⌘F)")
                ) {
                    if tab.searchController.isPresented {
                        tab.searchController.close()
                        if tab.usesNativeWinc { tab.syncWincSearch() }
                    } else {
                        tab.openFind()
                    }
                }
            }

            // Review annotations sidebar toggle.
            if tab.supportsReviewAnnotations {
                reviewNotesButton
            }

            // Open another file (`⌘O`).
            toolbarIconButton(
                systemName: "doc.badge.plus",
                active: false,
                help: String(localized: "Open File (⌘O)")
            ) {
                workspace.openFilePicker()
            }

            // Reload from disk (`⌘R`).
            toolbarIconButton(
                systemName: "arrow.clockwise",
                active: false,
                help: String(localized: "Reload from Disk (⌘R)")
            ) {
                tab.reloadFromDisk()
            }

            // Reveal in Finder.
            toolbarIconButton(
                systemName: "folder",
                active: false,
                help: String(localized: "Reveal in Finder")
            ) {
                NSWorkspace.shared.activateFileViewerSelecting([tab.url])
            }

            // Open with System App button.
            toolbarIconButton(
                systemName: "arrow.up.forward.app",
                active: false,
                help: String(localized: "Open with System App")
            ) {
                workspace.openActiveWithSystemApp()
            }

            // Per-format Preview Settings button.
            toolbarIconButton(
                systemName: "gearshape",
                active: false,
                help: String(localized: "Preview Settings")
            ) {
                workspace.openPreviewSettingsForActiveTab()
            }
        }
    }

    private var reviewNotesButton: some View {
        let count = annotationStore.unresolvedAnnotations(inFilePaths: nil).count
        return Button {
            withAnimation(.easeOut(duration: 0.16)) {
                workspace.isReviewInspectorVisible.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: workspace.isReviewInspectorVisible ? "text.bubble.fill" : "text.bubble")
                    .font(.system(size: 11.5, weight: .regular))
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 0.5)
                        .background(Capsule().fill(AdeckHighlight.solidFill))
                }
            }
            .foregroundStyle(workspace.isReviewInspectorVisible ? palette.accent : palette.textMuted)
            .padding(.horizontal, count > 0 ? 6 : 5)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(workspace.isReviewInspectorVisible ? palette.pillBg : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Toggle review notes (right-click or ⌘⇧C to annotate)"))
    }

    private func wincModePill(ctrl: WincEditorController) -> some View {
        let mode = ctrl.snapshot.previewMode
        return HStack(spacing: 1) {
            modeSegment(
                systemName: "chevron.left.forwardslash.chevron.right",
                selected: mode == .source,
                help: String(localized: "Source Mode")
            ) {
                workspace.setPreviewMode(.source, for: tab)
            }
            modeSegment(
                systemName: "rectangle.split.2x1",
                selected: mode == .split,
                help: String(localized: "Split Mode")
            ) {
                workspace.setPreviewMode(.split, for: tab)
            }
            modeSegment(
                systemName: "eye",
                selected: mode == .preview,
                help: String(localized: "Preview Mode")
            ) {
                workspace.setPreviewMode(.preview, for: tab)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(palette.pillBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private var htmlModePill: some View {
        HStack(spacing: 1) {
            modeSegment(
                systemName: "chevron.left.forwardslash.chevron.right",
                selected: tab.showHTMLSource,
                help: String(localized: "Source Mode")
            ) {
                tab.showHTMLSource = true
            }
            modeSegment(
                systemName: "globe",
                selected: !tab.showHTMLSource,
                help: String(localized: "Web Preview")
            ) {
                tab.showHTMLSource = false
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(palette.pillBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private func zoomControls(ctrl: WincEditorController) -> some View {
        let snap = ctrl.snapshot
        let pct = Int((snap.previewZoom * 100.0).rounded())
        return HStack(spacing: 2) {
            if snap.previewKind == .image, snap.mediaWidth > 0, snap.mediaHeight > 0 {
                Text(verbatim: "\(snap.mediaWidth) × \(snap.mediaHeight)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 6)
            } else if snap.previewKind == .pdf, snap.pageCount > 0 {
                Text("\(snap.currentPage) / \(snap.pageCount)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 6)
            }
            modeSegment(
                systemName: "minus",
                selected: false,
                help: String(localized: "Zoom Out (⌘-)")
            ) {
                ctrl.zoomBy(1.0 / 1.2)
            }
            Button(action: { ctrl.zoomFit() }) {
                Text("\(pct)%")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.text)
                    .frame(minWidth: 38, minHeight: 20)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Zoom to Fit (⌘0)"))
            modeSegment(
                systemName: "plus",
                selected: false,
                help: String(localized: "Zoom In (⌘+)")
            ) {
                ctrl.zoomBy(1.2)
            }
        }
        .padding(.horizontal, 3)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(palette.pillBg)
        )
    }

    private func modeSegment(
        systemName: String,
        selected: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? palette.text : palette.textMuted)
                .frame(width: 24, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(selected ? palette.surfaceBg : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func toolbarIconButton(
        systemName: String,
        active: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        WincToolbarIconButton(
            systemName: systemName,
            active: active,
            help: help,
            palette: palette,
            action: action
        )
    }

    private func editorOptionsMenu(ctrl: WincEditorController) -> some View {
        let snap = ctrl.snapshot
        return Menu {
            Toggle(isOn: Binding(
                get: { snap.wordWrap },
                set: { _ in tab.toggleWordWrap() }
            )) {
                Text(String(localized: "Word Wrap"))
            }
            Toggle(isOn: Binding(
                get: { snap.stickyScroll },
                set: { _ in tab.toggleStickyScroll() }
            )) {
                Text(String(localized: "Sticky Scroll"))
            }
            Toggle(isOn: Binding(
                get: { snap.minimap },
                set: { _ in tab.toggleMinimap() }
            )) {
                Text(String(localized: "Minimap"))
            }
            if tab.canShowGitBlame {
                Divider()
                Toggle(isOn: Binding(
                    get: { snap.blameGutterVisible },
                    set: { _ in tab.toggleBlameGutter() }
                )) {
                    Text(String(localized: "Git Blame"))
                }
                Toggle(isOn: Binding(
                    get: { snap.inlineBlameVisible },
                    set: { _ in tab.toggleInlineBlame() }
                )) {
                    Text(String(localized: "Inline Git Blame"))
                }
            }
            Divider()
            Button(String(localized: "Go to Line…")) {
                tab.openGoToLine()
            }
            Button(String(localized: "Go to Symbol…")) {
                tab.openOutline()
            }
            if tab.canReplaceInFile {
                Button(String(localized: "Find and Replace…")) {
                    tab.openReplace()
                }
            }
            Divider()
            Button(String(localized: "Fold All")) {
                ctrl.runCommand(WINC_CMD_FOLD_ALL)
            }
            Button(String(localized: "Unfold All")) {
                ctrl.runCommand(WINC_CMD_UNFOLD_ALL)
            }
            if tab.canFormatJSON {
                Divider()
                Button(String(localized: "Format JSON")) {
                    tab.formatJSON()
                }
                Button(String(localized: "Compact JSON")) {
                    tab.formatJSONCompact()
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(palette.textMuted)
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Editor View Options"))
    }
}

private struct WincToolbarIconButton: View {
    let systemName: String
    let active: Bool
    let help: String
    let palette: WincChromePalette
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(active ? palette.accent : (isHovered ? palette.text : palette.textMuted))
                .frame(width: 26, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(active ? palette.pillBg : (isHovered ? palette.hoverBg : Color.clear))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

// MARK: - Active Tab Content + Floating Find Bar + Sheet Strip

private struct WincWorkspaceTabBodyView: View {
    @ObservedObject var tab: WincWorkspaceTab
    @ObservedObject var workspace: WincWorkspaceController
    let palette: WincChromePalette

    private var webSearchRequest: PreviewWebSearchRequest? {
        guard tab.kind == .html, !tab.showHTMLSource, tab.searchController.isPresented else {
            return nil
        }
        return PreviewWebSearchRequest(
            query: tab.searchController.normalizedQuery,
            options: tab.searchController.options,
            activeIndex: tab.searchController.activeMatchIndex,
            inSelection: tab.searchController.findInSelection,
            selectionScopeToken: tab.searchController.selectionScopeToken
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            if tab.isInDiskConflict {
                WincDiskConflictBanner(
                    fileName: tab.fileName,
                    palette: palette,
                    onCompare: { tab.compareWithDisk() },
                    onUseDisk: { tab.resolveConflictUseDiskVersion() },
                    onKeepMine: { tab.resolveConflictKeepMine() }
                )
            } else if tab.isDeletedOnDisk {
                WincDeletedOnDiskBanner(
                    fileName: tab.fileName,
                    canRecreate: tab.wincController.snapshot.canSave,
                    palette: palette,
                    onRecreate: { _ = tab.wincController.save() },
                    onCloseTab: { _ = workspace.closeTab(tab.id) },
                    onDismiss: { tab.isDeletedOnDiskBannerDismissed = true }
                )
            }

            ZStack(alignment: .topTrailing) {
                mainCanvas
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if tab.supportsSearch && tab.searchController.isPresented {
                    WincWorkspaceFindBar(tab: tab, palette: palette)
                        .padding(.top, 10)
                        .padding(.trailing, 14)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                if tab.isGoToLinePresented {
                    WincGoToLinePopover(tab: tab, palette: palette)
                        .padding(.top, 10)
                        .padding(.trailing, 14)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                if tab.isOutlinePresented {
                    WincOutlinePopover(tab: tab, palette: palette)
                        .padding(.top, 10)
                        .padding(.trailing, 14)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let blameCommit = tab.inspectedBlameCommit {
                    WincBlameCommitPopover(
                        commit: blameCommit,
                        palette: palette,
                        onCopySHA: {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(blameCommit.oid, forType: .string)
                            tab.flashBanner(String(localized: "Copied"), isError: false)
                        },
                        onOpenGitLog: {
                            tab.openBlameInGitLog()
                        },
                        onDismiss: {
                            tab.inspectedBlameCommit = nil
                        }
                    )
                    .padding(.top, 10)
                    .padding(.trailing, 14)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }

            // Bottom sheet selector bar for multi-sheet `.xlsx` workbooks.
            if tab.wincController.snapshot.previewKind == .table,
               tab.wincController.snapshot.sheetNames.count > 1 {
                sheetBar(ctrl: tab.wincController)
            }

            // Compact Winc bottom status bar for editable source & split views.
            if tab.canShowSourceControls,
               tab.wincController.snapshot.previewMode != .preview {
                WincEditorStatusBarView(tab: tab, palette: palette)
            }
        }
    }

    @ViewBuilder
    private var mainCanvas: some View {
        if tab.kind == .audio, let audioController = tab.audioController {
            AudioPreviewView(
                controller: audioController,
                url: tab.url,
                relativePath: tab.resolvedReviewPath.filePath,
                palette: palette,
                onCopyBanner: { message in
                    tab.flashBanner(message, isError: false)
                },
                onReload: {
                    tab.reloadFromDisk()
                },
                onOpenWithSystemApp: {
                    workspace.openActiveWithSystemApp()
                }
            )
        } else if tab.kind == .html && !tab.showHTMLSource {
            PreviewWebView(
                htmlFile: tab.url,
                readAccessURL: tab.url.deletingLastPathComponent(),
                isRenderedHTMLPage: true,
                searchRequest: webSearchRequest,
                seedFromSelectionToken: tab.searchController.seedFromSelectionToken,
                onSeedSelection: { sel in
                    tab.searchController.applySeededSelection(sel)
                },
                onSearchResult: { res in
                    tab.searchController.updateResult(res)
                },
                onToggleSource: {
                    tab.showHTMLSource = true
                },
                onOpenWithSystemApp: {
                    workspace.openActiveWithSystemApp()
                }
            )
            .id(tab.htmlReloadToken)
        } else if let error = tab.loadError {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 28))
                    .foregroundStyle(palette.textMuted)
                Text(error)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.text)
                    .multilineTextAlignment(.center)
                Button(String(localized: "Open with System App")) {
                    workspace.openActiveWithSystemApp()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.surfaceBg)
        } else {
            WincEditorView(controller: tab.wincController)
        }
    }

    private func sheetBar(ctrl: WincEditorController) -> some View {
        let names = ctrl.snapshot.sheetNames
        let active = Int(ctrl.snapshot.activeSheet)
        return VStack(spacing: 0) {
            Divider().overlay(palette.border)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(names.enumerated()), id: \.offset) { idx, name in
                        Button(action: { ctrl.setActiveSheet(idx) }) {
                            Text(name)
                                .font(.system(size: 11, weight: idx == active ? .semibold : .regular))
                                .foregroundStyle(idx == active ? palette.text : palette.textMuted)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(idx == active ? palette.surfaceBg : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }
            .background(palette.frameBg)
        }
    }
}

private struct WincWorkspaceFindBar: View {
    @ObservedObject var tab: WincWorkspaceTab
    let palette: WincChromePalette

    @FocusState private var isFocused: Bool

    var body: some View {
        let search = tab.searchController
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if tab.canReplaceInFile {
                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            tab.isReplaceExpanded.toggle()
                        }
                    } label: {
                        Image(systemName: tab.isReplaceExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.textMuted)
                            .frame(width: 14, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Toggle Replace (⌘⌥F)"))
                }

                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textMuted)

                TextField(
                    String(localized: "Find"),
                    text: Binding(
                        get: { search.query },
                        set: { next in
                            search.query = next
                            if tab.usesNativeWinc {
                                tab.syncWincSearch()
                            }
                        }
                    )
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(palette.text)
                .frame(width: 170)
                .focused($isFocused)
                .onSubmit {
                    let backwards = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                    if tab.usesNativeWinc {
                        tab.stepWincSearch(backwards: backwards)
                    } else if backwards {
                        search.selectPreviousMatch()
                    } else {
                        search.selectNextMatch()
                    }
                }

                if !search.normalizedQuery.isEmpty {
                    let hasError = search.result.error != nil
                    let countText: String = {
                        if let error = search.result.error, !error.isEmpty {
                            return error
                        }
                        if search.result.count == 0 {
                            return "0/0"
                        }
                        return "\(max(search.activeMatchIndex + 1, 1))/\(search.result.count)"
                    }()
                    Text(verbatim: countText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(hasError ? Color.red : palette.textMuted)
                        .frame(minWidth: 36, alignment: .trailing)
                }

                optionToggle("Aa", active: search.options.matchCase, help: String(localized: "Match Case")) {
                    search.toggleMatchCase()
                    if tab.usesNativeWinc { tab.syncWincSearch() }
                }
                optionToggle("W", active: search.options.matchWholeWord, help: String(localized: "Whole Word")) {
                    search.toggleMatchWholeWord()
                    if tab.usesNativeWinc { tab.syncWincSearch() }
                }
                optionToggle(".*", active: search.options.useRegularExpression, help: String(localized: "Regular Expression")) {
                    search.toggleRegularExpression()
                    if tab.usesNativeWinc { tab.syncWincSearch() }
                }

                Button {
                    if tab.usesNativeWinc {
                        tab.stepWincSearch(backwards: true)
                    } else {
                        search.selectPreviousMatch()
                    }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textMuted)
                        .opacity(search.result.count == 0 ? 0.35 : 1.0)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(search.result.count == 0)
                .help(String(localized: "Previous Match (⇧↩)"))

                Button {
                    if tab.usesNativeWinc {
                        tab.stepWincSearch(backwards: false)
                    } else {
                        search.selectNextMatch()
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textMuted)
                        .opacity(search.result.count == 0 ? 0.35 : 1.0)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(search.result.count == 0)
                .help(String(localized: "Next Match (↩)"))

                Button {
                    search.close()
                    tab.isReplaceExpanded = false
                    if tab.usesNativeWinc { tab.syncWincSearch() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.textMuted)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help(ShortcutTooltipFormatter.tooltip(String(localized: "Close Search"), shortcut: "Esc"))
            }

            if tab.isReplaceExpanded && tab.canReplaceInFile {
                HStack(spacing: 6) {
                    Spacer().frame(width: 14)

                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textMuted)

                    TextField(
                        String(localized: "Replace"),
                        text: $tab.replaceText
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.text)
                    .frame(width: 170)
                    .onSubmit {
                        tab.replaceCurrentMatch()
                    }

                    Button {
                        tab.replaceCurrentMatch()
                    } label: {
                        Text(String(localized: "Replace"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.text)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(palette.pillBg)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .stroke(palette.border, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(search.result.count == 0)

                    Button {
                        tab.replaceAllMatches()
                    } label: {
                        Text(String(localized: "Replace All"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.text)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(palette.pillBg)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .stroke(palette.border, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(search.result.count == 0)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.popupBg)
                .shadow(color: Color.black.opacity(0.28), radius: 10, x: 0, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
        .autoFocusOnAppear($isFocused, trigger: search.focusToken)
        .onChange(of: isFocused) { _, focused in
            search.isFieldFocused = focused
        }
        .onDisappear {
            search.isFieldFocused = false
        }
    }

    private func optionToggle(
        _ title: String,
        active: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(active ? palette.accent : palette.textMuted)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(active ? palette.accent.opacity(0.18) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// MARK: - Disk Conflict & External Deletion Banners (ported from Winc conflict.rs)

private struct WincDiskConflictBanner: View {
    let fileName: String
    let palette: WincChromePalette
    let onCompare: () -> Void
    let onUseDisk: () -> Void
    let onKeepMine: () -> Void

    private var tintBg: Color {
        palette.isDark
            ? Color(red: 0.96, green: 0.65, blue: 0.14).opacity(0.14)
            : Color(red: 0.90, green: 0.56, blue: 0.05).opacity(0.11)
    }

    private var iconColor: Color {
        palette.isDark
            ? Color(red: 0.98, green: 0.75, blue: 0.24)
            : Color(red: 0.78, green: 0.45, blue: 0.02)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(iconColor)

                VStack(alignment: .leading, spacing: 1) {
                    Text(
                        String(
                            format: String(localized: "\"%@\" changed on disk"),
                            fileName
                        )
                    )
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.text)
                    .lineLimit(1)

                    Text(String(localized: "You have unsaved edits. Compare or choose which version to keep."))
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textMuted)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    bannerButton(
                        title: String(localized: "Compare"),
                        prominent: false,
                        action: onCompare
                    )
                    bannerButton(
                        title: String(localized: "Use Disk Version"),
                        prominent: true,
                        action: onUseDisk
                    )
                    bannerButton(
                        title: String(localized: "Keep Mine"),
                        prominent: false,
                        action: onKeepMine
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(tintBg)

            Divider().overlay(palette.border)
        }
    }

    private func bannerButton(
        title: String,
        prominent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(prominent ? Color.white : palette.text)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(prominent ? palette.accent : palette.pillBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(prominent ? Color.clear : palette.border, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct WincDeletedOnDiskBanner: View {
    let fileName: String
    let canRecreate: Bool
    let palette: WincChromePalette
    let onRecreate: () -> Void
    let onCloseTab: () -> Void
    let onDismiss: () -> Void

    private var tintBg: Color {
        palette.isDark
            ? Color(red: 0.94, green: 0.36, blue: 0.36).opacity(0.14)
            : Color(red: 0.86, green: 0.22, blue: 0.22).opacity(0.09)
    }

    private var iconColor: Color {
        palette.isDark
            ? Color(red: 0.97, green: 0.45, blue: 0.45)
            : Color(red: 0.78, green: 0.16, blue: 0.16)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.questionmark.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(iconColor)

                Text(
                    String(
                        format: String(localized: "\"%@\" was removed from disk"),
                        fileName
                    )
                )
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.text)
                .lineLimit(1)

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if canRecreate {
                        Button(action: onRecreate) {
                            Text(String(localized: "Save to Recreate"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(palette.accent)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    Button(action: onCloseTab) {
                        Text(String(localized: "Close Tab"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.text)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(palette.pillBg)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .stroke(palette.border, lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.textMuted)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Dismiss"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(tintBg)

            Divider().overlay(palette.border)
        }
    }
}

// MARK: - Go to Line, Document Outline & Bottom Status Bar

private struct WincGoToLinePopover: View {
    @ObservedObject var tab: WincWorkspaceTab
    let palette: WincChromePalette

    @FocusState private var isFocused: Bool

    var body: some View {
        let totalLines = max(1, tab.wincController.snapshot.lineCount)
        HStack(spacing: 8) {
            Image(systemName: "arrow.right.to.line")
                .font(.system(size: 11))
                .foregroundStyle(palette.textMuted)

            TextField(
                String(format: String(localized: "Line[:Column] (1–%lld)"), Int64(totalLines)),
                text: $tab.goToLineInput
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(palette.text)
            .frame(width: 170)
            .focused($isFocused)
            .onSubmit {
                tab.submitGoToLine()
            }

            Button {
                tab.submitGoToLine()
            } label: {
                Text(String(localized: "Go"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(palette.accent)
                    )
            }
            .buttonStyle(.plain)

            Button {
                tab.isGoToLinePresented = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textMuted)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Dismiss"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.popupBg)
                .shadow(color: Color.black.opacity(0.28), radius: 10, x: 0, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
        .autoFocusOnAppear($isFocused, trigger: tab.goToLineFocusToken)
    }
}

private struct WincOutlinePopover: View {
    @ObservedObject var tab: WincWorkspaceTab
    let palette: WincChromePalette

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @FocusState private var isFocused: Bool

    private var filtered: [WincDocumentSymbol] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return tab.outlineSymbols }
        return tab.outlineSymbols.filter { sym in
            sym.name.lowercased().contains(q)
                || (sym.container?.lowercased().contains(q) == true)
        }
    }

    var body: some View {
        let items = filtered
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.indent")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textMuted)

                TextField(
                    String(localized: "Filter symbols…"),
                    text: $query
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(palette.text)
                .focused($isFocused)
                .onChange(of: query) { _, _ in
                    selectedIndex = 0
                }
                .onSubmit {
                    if items.indices.contains(selectedIndex) {
                        tab.jumpToSymbol(items[selectedIndex])
                    } else if let first = items.first {
                        tab.jumpToSymbol(first)
                    }
                }
                .onKeyPress(.downArrow) {
                    if !items.isEmpty {
                        selectedIndex = min(selectedIndex + 1, items.count - 1)
                    }
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    if !items.isEmpty {
                        selectedIndex = max(selectedIndex - 1, 0)
                    }
                    return .handled
                }

                Button {
                    tab.isOutlinePresented = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.textMuted)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            Divider().overlay(palette.border)

            if items.isEmpty {
                Text(String(localized: "No symbols found"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textMuted)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { idx, sym in
                                Button {
                                    tab.jumpToSymbol(sym)
                                } label: {
                                    HStack(spacing: 6) {
                                        if sym.depth > 0 && query.isEmpty {
                                            Spacer()
                                                .frame(width: CGFloat(min(sym.depth, 4)) * 10)
                                        }
                                        Image(systemName: sym.systemImage)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(palette.accent)
                                            .frame(width: 14)

                                        Text(sym.name)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(palette.text)
                                            .lineLimit(1)

                                        if let container = sym.container, !container.isEmpty {
                                            Text(container)
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(palette.textDim)
                                                .lineLimit(1)
                                        }

                                        Spacer(minLength: 6)

                                        Text(verbatim: ":\(sym.line)")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(palette.textDim)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .fill(idx == selectedIndex ? palette.tabFill : Color.clear)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(idx)
                            }
                        }
                        .padding(4)
                    }
                    .frame(maxHeight: 280)
                    .onChange(of: selectedIndex) { _, next in
                        proxy.scrollTo(next, anchor: .center)
                    }
                }
            }
        }
        .frame(width: 310)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.popupBg)
                .shadow(color: Color.black.opacity(0.28), radius: 12, x: 0, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
        .autoFocusOnAppear($isFocused, trigger: tab.outlineFocusToken)
    }
}

private struct WincEditorStatusBarView: View {
    @ObservedObject var tab: WincWorkspaceTab
    let palette: WincChromePalette

    var body: some View {
        let ctrl = tab.wincController
        let snap = ctrl.snapshot
        let isCRLF = snap.lineEndingName.uppercased() == "CRLF"

        VStack(spacing: 0) {
            Divider().overlay(palette.border)

            HStack(spacing: 10) {
                // Clickable Ln / Col -> Go to Line (`⌃G`)
                Button {
                    tab.openGoToLine()
                } label: {
                    Text(
                        String(
                            format: String(localized: "Ln %lld, Col %lld"),
                            Int64(max(1, snap.cursorLine)),
                            Int64(max(1, snap.cursorCol))
                        )
                    )
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.textMuted)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Go to Line (⌃G)"))

                if snap.cursorCount > 1 {
                    Button {
                        ctrl.runCommand(WINC_CMD_COLLAPSE_CURSORS)
                    } label: {
                        Text(
                            String(
                                format: String(localized: "%lld cursors"),
                                Int64(snap.cursorCount)
                            )
                        )
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.accent)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Collapse Extra Cursors (Esc)"))
                }

                if snap.wordWrap {
                    Button {
                        tab.toggleWordWrap()
                    } label: {
                        Text(String(localized: "Wrap"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.accent)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Toggle Word Wrap (⌥Z)"))
                }

                if tab.canShowGitBlame {
                    Button {
                        tab.toggleBlameGutter()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                                .font(.system(size: 9.5))
                            Text(tab.isBlameLoading ? String(localized: "Blame…") : String(localized: "Blame"))
                                .font(.system(size: 10.5, weight: snap.blameGutterVisible ? .medium : .regular))
                        }
                        .foregroundStyle(snap.blameGutterVisible ? palette.accent : palette.textMuted)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Toggle Git Blame (⌃⌥B)"))
                }

                Spacer(minLength: 8)

                // Line ending switcher (LF / CRLF)
                Menu {
                    Button {
                        tab.convertLineEnding(crlf: false)
                    } label: {
                        if !isCRLF {
                            Label("LF", systemImage: "checkmark")
                        } else {
                            Text("LF")
                        }
                    }
                    Button {
                        tab.convertLineEnding(crlf: true)
                    } label: {
                        if isCRLF {
                            Label("CRLF", systemImage: "checkmark")
                        } else {
                            Text("CRLF")
                        }
                    }
                } label: {
                    Text(verbatim: snap.lineEndingName.isEmpty ? "LF" : snap.lineEndingName)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.textMuted)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(snap.isReadOnly)
                .help(String(localized: "Select Line Ending"))

                // Encoding switcher (Reopen with Encoding / Save with Encoding)
                Menu {
                    Menu(String(localized: "Reopen with Encoding")) {
                        ForEach(WincEditorViewPreferences.commonEncodings, id: \.self) { enc in
                            Button(enc) {
                                tab.reopenWithEncoding(enc)
                            }
                        }
                    }
                    if !snap.isReadOnly {
                        Menu(String(localized: "Save with Encoding")) {
                            ForEach(WincEditorViewPreferences.commonEncodings, id: \.self) { enc in
                                Button(enc) {
                                    tab.setSaveEncoding(enc)
                                }
                            }
                        }
                    }
                } label: {
                    Text(verbatim: snap.encodingName.isEmpty ? "UTF-8" : snap.encodingName)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.textMuted)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(String(localized: "Select Encoding"))

                if !snap.languageName.isEmpty {
                    Text(verbatim: snap.languageName)
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textDim)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 22)
            .background(palette.frameBg)
        }
    }
}

private struct WincBlameCommitPopover: View {
    let commit: WincBlameCommitInfo
    let palette: WincChromePalette
    let onCopySHA: () -> Void
    let onOpenGitLog: () -> Void
    let onDismiss: () -> Void

    private var formattedDate: String {
        guard commit.timestamp > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(commit.timestamp))
        return Self.dateFormatter.string(from: date)
    }

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        return df
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(verbatim: commit.shortOID)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(palette.accent.opacity(0.14))
                    )

                Text(commit.author)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.text)
                    .lineLimit(1)

                Spacer(minLength: 6)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.textMuted)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Dismiss"))
            }

            if !commit.summary.isEmpty {
                Text(commit.summary)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.text)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !formattedDate.isEmpty {
                Text(verbatim: formattedDate)
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textDim)
            }

            Divider().overlay(palette.border)

            HStack(spacing: 6) {
                Button(action: onCopySHA) {
                    Text(String(localized: "Copy SHA"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.text)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(palette.pillBg)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .stroke(palette.border, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)

                Button(action: onOpenGitLog) {
                    Text(String(localized: "Open Git Log"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(palette.accent)
                        )
                }
                .buttonStyle(.plain)

                Spacer()
            }
        }
        .padding(12)
        .frame(width: 310)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.popupBg)
                .shadow(color: Color.black.opacity(0.28), radius: 12, x: 0, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }
}
