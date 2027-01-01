import AppKit
import AdeckHUD
import AdeckCore
import Foundation
import SwiftUI

// MARK: - Inline Diff Review Annotations

struct DiffReviewAnnotation: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let filePath: String
    var startLine: Int
    var endLine: Int
    var codeSnippet: String?
    var body: String
    var isResolved: Bool
    let createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        filePath: String,
        startLine: Int,
        endLine: Int? = nil,
        codeSnippet: String? = nil,
        body: String,
        isResolved: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        let clampedStart = max(1, startLine)
        let clampedEnd = max(clampedStart, endLine ?? clampedStart)
        self.id = id
        self.filePath = filePath
        self.startLine = clampedStart
        self.endLine = clampedEnd
        self.codeSnippet = codeSnippet?.trimmingCharacters(in: .newlines)
        self.body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        self.isResolved = isResolved
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    var lineRangeLabel: String {
        startLine == endLine ? "L\(startLine)" : "L\(startLine)-L\(endLine)"
    }
}

/// Resolves git repository root and repo-relative file path so annotations added
/// in `WincWorkspace` (absolute file URLs) share the exact same path keys as
/// `DiffReviewWindow` (repo-relative paths).
enum DiffReviewPathResolver {
    struct Resolved: Equatable, Sendable {
        let repositoryRoot: String?
        let filePath: String
    }

    static func resolve(url: URL, fileManager: FileManager = .default) -> Resolved {
        guard url.isFileURL else {
            return Resolved(repositoryRoot: nil, filePath: url.path(percentEncoded: false))
        }
        let fullPath = url.standardizedFileURL.path(percentEncoded: false)
        // Walk ancestors using NSString path operations instead of
        // URL.deletingLastPathComponent(): on bridged NSURL instances (e.g.
        // from FileManager.contentsOfDirectory or NSPasteboard), deleting the
        // last component of `file:///` yields `file:///../`, `file:///../../`,
        // etc. forever and hangs the main thread for files outside a git repo.
        var currentDir = (fullPath as NSString).deletingLastPathComponent
        var remainingSteps = 256

        while !currentDir.isEmpty, remainingSteps > 0 {
            remainingSteps -= 1
            let gitEntry = (currentDir as NSString).appendingPathComponent(".git")
            if fileManager.fileExists(atPath: gitEntry) {
                let prefix = currentDir.hasSuffix("/") ? currentDir : currentDir + "/"
                if fullPath.hasPrefix(prefix) {
                    return Resolved(
                        repositoryRoot: currentDir,
                        filePath: String(fullPath.dropFirst(prefix.count))
                    )
                }
                return Resolved(repositoryRoot: currentDir, filePath: fullPath)
            }
            if currentDir == "/" {
                break
            }
            let parent = (currentDir as NSString).deletingLastPathComponent
            if parent == currentDir || parent.isEmpty {
                break
            }
            currentDir = parent
        }

        return Resolved(repositoryRoot: nil, filePath: fullPath)
    }
}

/// Manages line-anchored diff review comments across files and composes a
/// single coherent batch prompt to send back to a coding agent.
///
/// The shared live store is intentionally ephemeral (in-memory only) and drops
/// sent annotations as soon as they are delivered to an Agent.
@MainActor
final class DiffReviewAnnotationStore: ObservableObject {
    static let shared = DiffReviewAnnotationStore(persistToDefaults: false)

    private static let defaultsKey = "diffReview.inlineAnnotations.v1"

    @Published private(set) var annotations: [DiffReviewAnnotation] = []
    private let defaults: UserDefaults?

    init(defaults: UserDefaults = .ghostty, persistToDefaults: Bool = true) {
        self.defaults = persistToDefaults ? defaults : nil
        if persistToDefaults {
            load()
        }
    }

    func annotations(forFile path: String, includeResolved: Bool = true) -> [DiffReviewAnnotation] {
        annotations
            .filter { $0.filePath == path && (includeResolved || !$0.isResolved) }
            .sorted {
                if $0.isResolved != $1.isResolved { return !$0.isResolved }
                if $0.startLine != $1.startLine { return $0.startLine < $1.startLine }
                return $0.createdAt < $1.createdAt
            }
    }

    func unresolvedAnnotations(inFilePaths allowedPaths: Set<String>? = nil) -> [DiffReviewAnnotation] {
        annotations
            .filter { item in
                guard !item.isResolved else { return false }
                if let allowedPaths {
                    return allowedPaths.contains(item.filePath)
                }
                return true
            }
            .sorted {
                if $0.filePath != $1.filePath { return $0.filePath < $1.filePath }
                if $0.startLine != $1.startLine { return $0.startLine < $1.startLine }
                return $0.createdAt < $1.createdAt
            }
    }

    func unresolvedCount(forFile path: String) -> Int {
        annotations.count { $0.filePath == path && !$0.isResolved }
    }

    @discardableResult
    func add(
        filePath: String,
        startLine: Int,
        endLine: Int? = nil,
        codeSnippet: String? = nil,
        body: String
    ) -> DiffReviewAnnotation? {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !filePath.isEmpty else { return nil }
        let annotation = DiffReviewAnnotation(
            filePath: filePath,
            startLine: startLine,
            endLine: endLine,
            codeSnippet: codeSnippet,
            body: trimmed
        )
        annotations.append(annotation)
        persist()
        FloatingBubbleCoordinator.shared.noteFeatureUsed(FloatingBubbleID.inlineReviewAnnotation)
        return annotation
    }

    func update(
        id: UUID,
        body: String,
        startLine: Int? = nil,
        endLine: Int? = nil
    ) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = annotations.firstIndex(where: { $0.id == id }) else { return }
        annotations[index].body = trimmed
        if let startLine {
            annotations[index].startLine = max(1, startLine)
        }
        if let endLine {
            annotations[index].endLine = max(annotations[index].startLine, endLine)
        } else if annotations[index].endLine < annotations[index].startLine {
            annotations[index].endLine = annotations[index].startLine
        }
        annotations[index].updatedAt = Date()
        persist()
    }

    func toggleResolved(id: UUID) {
        guard let index = annotations.firstIndex(where: { $0.id == id }) else { return }
        annotations[index].isResolved.toggle()
        annotations[index].updatedAt = Date()
        persist()
    }

    func remove(id: UUID) {
        annotations.removeAll { $0.id == id }
        persist()
    }

    func remove(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        annotations.removeAll { ids.contains($0.id) }
        persist()
    }

    func clear(inFilePaths allowedPaths: Set<String>? = nil) {
        if let allowedPaths {
            annotations.removeAll { allowedPaths.contains($0.filePath) }
        } else {
            annotations.removeAll()
        }
        persist()
    }

    func clearResolved(forFile path: String? = nil) {
        annotations.removeAll { item in
            item.isResolved && (path == nil || item.filePath == path)
        }
        persist()
    }

    /// Adjusts pinned line numbers after an edit shifts lines in a file.
    func shiftLines(inFile path: String, afterLine pivotLine: Int, delta: Int) {
        guard delta != 0 else { return }
        var changed = false
        for index in annotations.indices where annotations[index].filePath == path {
            if annotations[index].startLine > pivotLine {
                annotations[index].startLine = max(1, annotations[index].startLine + delta)
                annotations[index].endLine = max(annotations[index].startLine, annotations[index].endLine + delta)
                changed = true
            } else if annotations[index].endLine > pivotLine {
                annotations[index].endLine = max(annotations[index].startLine, annotations[index].endLine + delta)
                changed = true
            }
        }
        if changed { persist() }
    }

    /// Composes a single line-anchored batch prompt containing all unresolved
    /// review notes and optional extra instructions so the agent revises
    /// everything in one coherent pass.
    func composeBatchPrompt(
        inFilePaths allowedPaths: Set<String>? = nil,
        includeResolved: Bool = false,
        additionalPrompt: String? = nil
    ) -> String? {
        let items: [DiffReviewAnnotation] = includeResolved
            ? annotations.filter { allowedPaths?.contains($0.filePath) ?? true }
            : unresolvedAnnotations(inFilePaths: allowedPaths)
        return Self.formatBatchPrompt(items, additionalPrompt: additionalPrompt)
    }

    nonisolated static func formatBatchPrompt(
        _ items: [DiffReviewAnnotation],
        additionalPrompt: String? = nil
    ) -> String? {
        guard !items.isEmpty else { return nil }
        let sorted = items.sorted {
            if $0.filePath != $1.filePath { return $0.filePath < $1.filePath }
            if $0.startLine != $1.startLine { return $0.startLine < $1.startLine }
            return $0.createdAt < $1.createdAt
        }

        var lines: [String] = [
            "Please review and address the following inline diff comments in one cohesive pass:",
            "",
        ]

        for (offset, item) in sorted.enumerated() {
            lines.append("\(offset + 1). `\(item.filePath):\(item.lineRangeLabel)`")
            if let snippet = item.codeSnippet, !snippet.isEmpty {
                let previewLines = snippet
                    .components(separatedBy: .newlines)
                    .prefix(4)
                    .map { "   > \($0)" }
                lines.append(contentsOf: previewLines)
            }
            lines.append("   Feedback: \(item.body)")
            lines.append("")
        }

        let trimmedExtra = additionalPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedExtra.isEmpty {
            lines.append("Additional instructions:")
            lines.append(trimmedExtra)
            lines.append("")
        }

        lines.append("After applying all revisions, briefly summarize how each numbered item was resolved.")
        return lines.joined(separator: "\n")
    }

    private func load() {
        guard let defaults,
              let data = defaults.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode([DiffReviewAnnotation].self, from: data) else {
            return
        }
        annotations = decoded
    }

    private func persist() {
        guard let defaults,
              let data = try? JSONEncoder().encode(annotations) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

// MARK: - Live Agent Target Discovery & Delivery

struct DiffReviewAgentTarget: Identifiable, Equatable {
    let id: String
    let agentID: String
    let sessionID: String
    let displayName: String
    let subtitle: String
    let cwd: String?
    let matchesRepository: Bool
}

@MainActor
enum DiffReviewAgentDelivery {
    static func availableTargets(repositoryRoot: String?) -> [DiffReviewAgentTarget] {
        let normalizedRoot = repositoryRoot.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        var seen = Set<String>()
        var rawTargets: [(
            key: String,
            agentID: String,
            sessionID: String,
            baseLabel: String,
            subtitle: String,
            cwd: String?,
            matchesRepository: Bool
        )] = []

        for window in NSApp.windows {
            guard let controller = window.windowController as? BaseTerminalController else { continue }
            for surface in controller.surfaceTree where !surface.processExited {
                guard let match = AdeckHUDManager.shared.session(forSurfaceId: surface.id.uuidString),
                      AgentSessionActions.isLiveForegroundSession(surface: surface, session: match.session)
                else {
                    continue
                }
                let source = AgentSessionRecord.source(forSessionSource: match.session.source)
                let sessionID = match.session.displaySessionId(sessionId: match.sessionId)
                let key = "\(source.id)::\(sessionID)"
                guard !sessionID.isEmpty, seen.insert(key).inserted else { continue }

                let cwd = match.session.cwd ?? surface.pwd
                let matchesRepo: Bool
                if let normalizedRoot, let cwd {
                    let normalizedCwd = URL(fileURLWithPath: cwd).standardizedFileURL.path
                    matchesRepo = normalizedCwd == normalizedRoot
                        || normalizedCwd.hasPrefix(normalizedRoot + "/")
                        || normalizedRoot.hasPrefix(normalizedCwd + "/")
                } else {
                    matchesRepo = false
                }

                let sessionTitle = AgentTargetLabelFormatter.resolvedSessionTitle(
                    sourceID: source.id,
                    sessionID: sessionID,
                    session: match.session,
                    controllerTitleOverride: controller.titleOverride,
                    surfaceTitle: surface.title
                )
                let workspaceLabel = AgentTargetLabelFormatter.workspaceLabel(
                    cwd: cwd,
                    remoteHost: match.session.remoteHostName
                )
                let baseLabel = AgentTargetLabelFormatter.menuLabel(
                    sessionTitle: sessionTitle,
                    agentDisplayName: source.displayName,
                    workspaceLabel: workspaceLabel,
                    status: match.session.status
                )
                let subtitle = cwd.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? sessionID
                rawTargets.append((
                    key: key,
                    agentID: source.id,
                    sessionID: sessionID,
                    baseLabel: baseLabel,
                    subtitle: subtitle,
                    cwd: cwd,
                    matchesRepository: matchesRepo
                ))
            }
        }

        let finalLabels = AgentTargetLabelFormatter.disambiguatedLabels(
            baseLabels: rawTargets.map(\.baseLabel),
            sessionIDs: rawTargets.map(\.sessionID)
        )

        let targets = zip(rawTargets, finalLabels).map { raw, displayName in
            DiffReviewAgentTarget(
                id: raw.key,
                agentID: raw.agentID,
                sessionID: raw.sessionID,
                displayName: displayName,
                subtitle: raw.subtitle,
                cwd: raw.cwd,
                matchesRepository: raw.matchesRepository
            )
        }

        return targets.sorted { lhs, rhs in
            if lhs.matchesRepository != rhs.matchesRepository {
                return lhs.matchesRepository
            }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    static func formatSelectionPrompt(
        filePath: String,
        lineRange: FileLineRange?,
        selectedText: String?
    ) -> String {
        let reference: String
        if let lineRange {
            let lineLabel = lineRange.startLine == lineRange.endLine
                ? "L\(lineRange.startLine)"
                : "L\(lineRange.startLine)-L\(lineRange.endLine)"
            reference = "`\(filePath):\(lineLabel)`"
        } else {
            reference = "`\(filePath)`"
        }
        let trimmed = selectedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return reference
        }
        return "\(reference)\n```\n\(trimmed)\n```"
    }

    @discardableResult
    static func send(_ prompt: String, to target: DiffReviewAgentTarget) -> Bool {
        AgentSessionActions.sendMessageToLiveSession(
            prompt,
            agentID: target.agentID,
            sessionID: target.sessionID,
            focusTerminal: true
        )
    }

    static func copyToClipboard(_ prompt: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(prompt, forType: .string)
    }
}

// MARK: - In-Place Annotation Popover

/// Presents a lightweight transient `NSPopover` anchored right next to the clicked
/// or selected code inside `WincEditorNSView`, supporting `⌘↩` submit and `Esc` cancel.
@MainActor
final class DiffReviewAnnotationPopoverController: NSObject, NSPopoverDelegate {
    static let shared = DiffReviewAnnotationPopoverController()

    private var popover: NSPopover?

    func dismiss() {
        popover?.performClose(nil)
        popover = nil
    }

    func present(
        filePath: String,
        anchor: WincEditorAnnotationAnchor,
        onSubmitted: (() -> Void)? = nil
    ) {
        dismiss()
        guard anchor.sourceView.window != nil else { return }

        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self

        let rootView = DiffReviewInlineComposerPopoverView(
            filePath: filePath,
            initialStartLine: anchor.startLine,
            initialEndLine: anchor.endLine,
            snippet: anchor.snippet,
            onCancel: { [weak self] in
                self?.dismiss()
            },
            onSubmit: { [weak self] startLine, endLine, body in
                _ = DiffReviewAnnotationStore.shared.add(
                    filePath: filePath,
                    startLine: startLine,
                    endLine: endLine,
                    codeSnippet: anchor.snippet,
                    body: body
                )
                self?.dismiss()
                onSubmitted?()
            }
        )
        .preferredColorScheme(IsolatedPreviewHost.preferredColorScheme)

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.preferredContentSize]
        pop.contentViewController = hosting
        self.popover = pop

        pop.show(
            relativeTo: anchor.anchorRectInView,
            of: anchor.sourceView,
            preferredEdge: .maxY
        )
    }

    func popoverDidClose(_ notification: Notification) {
        if let closed = notification.object as? NSPopover, closed === popover {
            popover = nil
        }
    }
}

private struct DiffReviewInlineComposerPopoverView: View {
    let filePath: String
    let snippet: String?
    let onCancel: () -> Void
    let onSubmit: (_ startLine: Int, _ endLine: Int, _ body: String) -> Void

    @State private var startLine: Int
    @State private var endLine: Int
    @State private var bodyText: String = ""

    init(
        filePath: String,
        initialStartLine: Int,
        initialEndLine: Int,
        snippet: String?,
        onCancel: @escaping () -> Void,
        onSubmit: @escaping (_ startLine: Int, _ endLine: Int, _ body: String) -> Void
    ) {
        self.filePath = filePath
        self.snippet = snippet
        self.onCancel = onCancel
        self.onSubmit = onSubmit
        let clampedStart = max(1, initialStartLine)
        let clampedEnd = max(clampedStart, initialEndLine)
        _startLine = State(initialValue: clampedStart)
        _endLine = State(initialValue: clampedEnd)
    }

    private var canSubmit: Bool {
        !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "text.bubble.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AdeckHighlight.foreground)
                Text(String(localized: "Add Review Note"))
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 6)
                Text((filePath as NSString).lastPathComponent)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            HStack(spacing: 6) {
                Text(String(localized: "Lines"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Stepper(
                    value: $startLine,
                    in: 1...999_999,
                    onEditingChanged: { _ in
                        if endLine < startLine { endLine = startLine }
                    }
                ) {
                    Text(verbatim: "L\(startLine)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                }
                .controlSize(.mini)

                Text("–")
                    .foregroundStyle(.secondary)

                Stepper(value: $endLine, in: max(1, startLine)...999_999) {
                    Text(verbatim: "L\(endLine)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                }
                .controlSize(.mini)
                Spacer()
            }

            if let snippet, !snippet.isEmpty {
                Text(snippet)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                    )
            }

            DiffReviewShortcutTextEditor(
                text: $bodyText,
                placeholder: String(localized: "Write your review comment…"),
                onSubmit: {
                    if canSubmit {
                        onSubmit(startLine, endLine, bodyText)
                    }
                },
                onCancel: onCancel
            )
            .frame(height: 82)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.primary.opacity(0.14), lineWidth: 1)
            )

            HStack(spacing: 8) {
                Button(String(localized: "Cancel")) {
                    onCancel()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

                Spacer()

                Text(verbatim: "⌘↩")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)

                Button(String(localized: "Add Comment")) {
                    if canSubmit {
                        onSubmit(startLine, endLine, bodyText)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canSubmit)
            }
        }
        .padding(12)
        .frame(width: 340)
    }
}

/// Multi-line AppKit text view for review inputs with optional automatic focus,
/// `⌘↩` submit, `Esc` dismiss, and full CJK IME support.
private struct DiffReviewShortcutTextEditor: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var autoFocus: Bool = true
    let onSubmit: () -> Void
    let onCancel: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let textView = ShortcutNSTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 12)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 5, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.placeholderText = placeholder
        textView.onSubmit = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onSubmit()
        }
        textView.onCancel = onCancel.map { _ in
            { [weak coordinator = context.coordinator] in
                coordinator?.parent.onCancel?()
            }
        }
        textView.string = text

        scrollView.documentView = textView

        if autoFocus {
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? ShortcutNSTextView else { return }
        if textView.string != text {
            textView.string = text
        }
        textView.placeholderText = placeholder
        textView.needsDisplay = true
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: DiffReviewShortcutTextEditor

        init(parent: DiffReviewShortcutTextEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
            textView.needsDisplay = true
        }
    }

    private final class ShortcutNSTextView: NSTextView, EscapeConsumingTextView {
        var placeholderText: String = ""
        var onSubmit: (() -> Void)?
        var onCancel: (() -> Void)?

        override func keyDown(with event: NSEvent) {
            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if !hasMarkedText() {
                if mods == .command, event.keyCode == 36 || event.keyCode == 76 {
                    onSubmit?()
                    return
                }
                if mods.isEmpty, event.keyCode == 53, let onCancel {
                    onCancel()
                    return
                }
            }
            super.keyDown(with: event)
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard string.isEmpty, !placeholderText.isEmpty else { return }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]
            let inset = textContainerInset
            let padding = textContainer?.lineFragmentPadding ?? 5
            let rect = NSRect(
                x: inset.width + padding,
                y: inset.height,
                width: max(0, bounds.width - (inset.width + padding) * 2),
                height: max(0, bounds.height - inset.height * 2)
            )
            (placeholderText as NSString).draw(in: rect, withAttributes: attrs)
        }
    }
}

// MARK: - Review Annotations Inspector View

struct DiffReviewAnnotationsInspectorView: View {
    let repositoryRoot: String?
    let selectedFilePath: String?
    let currentCursorLine: Int
    let currentAnchorProvider: () -> WincEditorLineRangeResolver.Result
    var onJumpToAnnotation: ((DiffReviewAnnotation) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared
    @ObservedObject private var annotationStore = DiffReviewAnnotationStore.shared

    @State private var scopeAllFiles = true
    @State private var isComposing = false
    @State private var draftStartLine = 1
    @State private var draftEndLine = 1
    @State private var draftBody = ""
    @State private var draftSnippet: String?
    @State private var additionalPrompt = ""
    @State private var editingID: UUID?
    @State private var editBody = ""
    @State private var deliveryNotice: String?
    @State private var deliveryNoticeIsError = false
    @State private var noticeTask: Task<Void, Never>?

    private var activeScopePaths: Set<String>? {
        guard !scopeAllFiles else { return nil }
        guard let selectedFilePath else { return [] }
        return [selectedFilePath]
    }

    private var pendingAnnotationsToSend: [DiffReviewAnnotation] {
        annotationStore.unresolvedAnnotations(inFilePaths: activeScopePaths)
    }

    private var activePendingCount: Int {
        pendingAnnotationsToSend.count
    }

    private var displayedAnnotations: [DiffReviewAnnotation] {
        if scopeAllFiles {
            return annotationStore.annotations
                .sorted {
                    if $0.filePath != $1.filePath { return $0.filePath < $1.filePath }
                    if $0.startLine != $1.startLine { return $0.startLine < $1.startLine }
                    return $0.createdAt < $1.createdAt
                }
        }
        guard let selectedFilePath else { return [] }
        return annotationStore.annotations(forFile: selectedFilePath, includeResolved: true)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            if isComposing {
                composerCard
                Divider()
            }
            annotationsList
            Divider()
            batchDeliveryFooter
        }
        .background(WincChromePalette.forScheme(colorScheme).surfaceBg)
        .onDisappear {
            noticeTask?.cancel()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(AdeckHighlight.foreground)
            Text(String(localized: "Review Notes"))
                .font(.system(size: 12, weight: .semibold))
            if activePendingCount > 0 {
                Text("\(activePendingCount)")
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(AdeckHighlight.solidFill))
            }
            Spacer(minLength: 4)
            Button {
                beginNewComment()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .bold))
                    Text(String(format: String(localized: "Ln %lld"), Int64(max(1, currentCursorLine))))
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(AdeckHighlight.accent.opacity(0.14))
                )
                .foregroundStyle(AdeckHighlight.foreground)
            }
            .buttonStyle(.plain)
            .disabled(selectedFilePath == nil)
            .help(String(localized: "Annotate current line (⌘⇧C)"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var composerCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(String(localized: "Lines"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Stepper(
                    value: $draftStartLine,
                    in: 1...999_999,
                    onEditingChanged: { _ in
                        if draftEndLine < draftStartLine { draftEndLine = draftStartLine }
                    }
                ) {
                    Text(verbatim: "L\(draftStartLine)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                }
                .controlSize(.mini)

                Text("–")
                    .foregroundStyle(.secondary)

                Stepper(value: $draftEndLine, in: max(1, draftStartLine)...999_999) {
                    Text(verbatim: "L\(draftEndLine)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                }
                .controlSize(.mini)
                Spacer()
            }

            if let snippet = draftSnippet, !snippet.isEmpty {
                Text(snippet)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                    )
            }

            DiffReviewShortcutTextEditor(
                text: $draftBody,
                placeholder: String(localized: "Write your review comment…"),
                onSubmit: {
                    commitNewComment()
                },
                onCancel: {
                    isComposing = false
                    draftBody = ""
                    draftSnippet = nil
                }
            )
            .frame(minHeight: 58, maxHeight: 96)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            )

            HStack(spacing: 6) {
                Button(String(localized: "Cancel")) {
                    isComposing = false
                    draftBody = ""
                    draftSnippet = nil
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

                Spacer()

                Text(verbatim: "⌘↩")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)

                Button(String(localized: "Add Comment")) {
                    commitNewComment()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(draftBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(AdeckHighlight.accent.opacity(0.04))
    }

    private var annotationsList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Picker("", selection: $scopeAllFiles) {
                    Text(String(localized: "This File")).tag(false)
                    Text(String(localized: "All Files")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)

                Spacer(minLength: 4)

                if !displayedAnnotations.isEmpty {
                    Button {
                        annotationStore.clear(
                            inFilePaths: scopeAllFiles ? nil : selectedFilePath.map { [$0] }
                        )
                    } label: {
                        Text(String(localized: "Clear"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Clear displayed review notes"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

            Divider()

            if displayedAnnotations.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "text.bubble")
                        .font(.system(size: 20))
                        .foregroundStyle(.tertiary)
                    Text(String(localized: "No review notes yet"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(String(localized: "Right-click any line or press ⌘⇧C to add a note, then batch-send to your Agent."))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(displayedAnnotations) { item in
                            annotationRow(item)
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    private func annotationRow(_ item: DiffReviewAnnotation) -> some View {
        let isEditing = editingID == item.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if item.isResolved {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.green)
                }

                Text(verbatim: item.lineRangeLabel)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(item.isResolved ? Color.secondary : AdeckHighlight.foreground)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill((item.isResolved ? Color.secondary : AdeckHighlight.accent).opacity(0.14))
                    )

                if scopeAllFiles {
                    Text((item.filePath as NSString).lastPathComponent)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.filePath)
                }

                Spacer(minLength: 4)

                Button {
                    annotationStore.toggleResolved(id: item.id)
                } label: {
                    Image(systemName: item.isResolved ? "arrow.uturn.backward.circle" : "checkmark.circle")
                        .font(.system(size: 10.5))
                        .foregroundStyle(item.isResolved ? .green : .secondary)
                }
                .buttonStyle(.plain)
                .help(item.isResolved
                      ? String(localized: "Mark as Unresolved")
                      : String(localized: "Mark as Resolved"))

                Button {
                    editingID = item.id
                    editBody = item.body
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Edit comment"))

                Button {
                    annotationStore.remove(id: item.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Delete comment"))
            }

            if let snippet = item.codeSnippet, !snippet.isEmpty {
                Text(snippet)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.primary.opacity(0.04))
                    )
            }

            if isEditing {
                DiffReviewShortcutTextEditor(
                    text: $editBody,
                    placeholder: String(localized: "Write your review comment…"),
                    onSubmit: {
                        annotationStore.update(id: item.id, body: editBody)
                        editingID = nil
                    },
                    onCancel: {
                        editingID = nil
                    }
                )
                .frame(minHeight: 48, maxHeight: 84)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                )
                HStack(spacing: 6) {
                    Button(String(localized: "Cancel")) { editingID = nil }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(verbatim: "⌘↩")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    Button(String(localized: "Save")) {
                        annotationStore.update(id: item.id, body: editBody)
                        editingID = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
            } else {
                Text(item.body)
                    .font(.system(size: 11.5))
                    .foregroundStyle(item.isResolved ? .secondary : .primary)
                    .strikethrough(item.isResolved, color: .secondary.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(item.isResolved ? 0.65 : 0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onTapGesture {
            guard !isEditing else { return }
            onJumpToAnnotation?(item)
        }
        .contextMenu {
            if let onJumpToAnnotation {
                Button {
                    onJumpToAnnotation(item)
                } label: {
                    Label(String(localized: "Jump to Line"), systemImage: "arrow.turn.down.right")
                }
            }

            Menu {
                let targets = DiffReviewAgentDelivery.availableTargets(repositoryRoot: repositoryRoot)
                if targets.isEmpty {
                    Text(String(localized: "No live agents detected"))
                } else {
                    ForEach(targets) { target in
                        Button {
                            sendItems([item], to: target)
                        } label: {
                            Text(target.matchesRepository ? "★ \(target.displayName)" : target.displayName)
                        }
                    }
                }
                Divider()
                Button {
                    if let prompt = DiffReviewAnnotationStore.formatBatchPrompt([item]) {
                        DiffReviewAgentDelivery.copyToClipboard(prompt)
                        flashNotice(String(localized: "Copied note prompt to clipboard"), isError: false)
                    }
                } label: {
                    Label(String(localized: "Copy Note Prompt"), systemImage: "doc.on.doc")
                }
            } label: {
                Label(String(localized: "Execute"), systemImage: "play.fill")
            }

            Divider()

            Button {
                DiffReviewAgentDelivery.copyToClipboard("\(item.filePath):\(item.lineRangeLabel)")
                flashNotice(String(localized: "Copied line reference"), isError: false)
            } label: {
                Label(String(localized: "Copy Line Reference"), systemImage: "link")
            }

            Button {
                DiffReviewAgentDelivery.copyToClipboard(item.body)
                flashNotice(String(localized: "Copied note text"), isError: false)
            } label: {
                Label(String(localized: "Copy Note Text"), systemImage: "doc.on.doc")
            }

            Divider()

            Button {
                editingID = item.id
                editBody = item.body
            } label: {
                Label(String(localized: "Edit comment"), systemImage: "pencil")
            }

            Button {
                annotationStore.toggleResolved(id: item.id)
            } label: {
                Label(
                    item.isResolved
                        ? String(localized: "Mark as Unresolved")
                        : String(localized: "Mark as Resolved"),
                    systemImage: item.isResolved ? "arrow.uturn.backward.circle" : "checkmark.circle"
                )
            }

            Divider()

            Button(role: .destructive) {
                annotationStore.remove(id: item.id)
            } label: {
                Label(String(localized: "Delete comment"), systemImage: "trash")
            }
        }
    }

    private var batchDeliveryFooter: some View {
        let targets = DiffReviewAgentDelivery.availableTargets(repositoryRoot: repositoryRoot)
        return VStack(alignment: .leading, spacing: 8) {
            if let deliveryNotice {
                HStack(spacing: 5) {
                    Image(systemName: deliveryNoticeIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(deliveryNoticeIsError ? .orange : .green)
                    Text(deliveryNotice)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            DiffReviewShortcutTextEditor(
                text: $additionalPrompt,
                placeholder: String(localized: "Additional instructions (optional)…"),
                autoFocus: false,
                onSubmit: {
                    if activePendingCount > 0, targets.count == 1, let soleTarget = targets.first {
                        sendBatch(to: soleTarget)
                    }
                },
                onCancel: nil
            )
            .frame(height: 54)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            )

            HStack(spacing: 6) {
                Menu {
                    if targets.isEmpty {
                        Text(String(localized: "No live agents detected"))
                    } else {
                        ForEach(targets) { target in
                            Button {
                                sendBatch(to: target)
                            } label: {
                                Text(target.matchesRepository ? "★ \(target.displayName)" : target.displayName)
                            }
                        }
                    }
                    Divider()
                    Button {
                        copyBatchPrompt()
                    } label: {
                        Label(String(localized: "Copy Batch Prompt"), systemImage: "doc.on.doc")
                    }
                    if activePendingCount > 0 {
                        Divider()
                        Button(role: .destructive) {
                            annotationStore.clear(inFilePaths: activeScopePaths)
                        } label: {
                            Label(
                                scopeAllFiles
                                    ? String(localized: "Clear All Notes")
                                    : String(localized: "Clear File Notes"),
                                systemImage: "trash"
                            )
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 10))
                        Text(String(
                            format: String(localized: "Execute (%lld)"),
                            Int64(activePendingCount)
                        ))
                        .font(.system(size: 11.5, weight: .semibold))
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(activePendingCount > 0 ? AdeckHighlight.solidFill : Color.secondary.opacity(0.25))
                    )
                    .foregroundStyle(.white)
                }
                .menuStyle(.borderlessButton)
                .disabled(activePendingCount == 0)
            }
        }
        .padding(10)
    }

    private func beginNewComment() {
        let resolved = currentAnchorProvider()
        draftStartLine = max(1, resolved.startLine)
        draftEndLine = max(draftStartLine, resolved.endLine)
        draftSnippet = resolved.snippet
        draftBody = ""
        isComposing = true
    }

    private func commitNewComment() {
        guard let selectedFilePath else { return }
        if annotationStore.add(
            filePath: selectedFilePath,
            startLine: draftStartLine,
            endLine: draftEndLine,
            codeSnippet: draftSnippet,
            body: draftBody
        ) != nil {
            isComposing = false
            draftBody = ""
            draftSnippet = nil
        }
    }

    private func sendBatch(to target: DiffReviewAgentTarget) {
        sendItems(
            pendingAnnotationsToSend,
            to: target,
            extraPrompt: additionalPrompt,
            clearExtraPromptOnSuccess: true
        )
    }

    private func sendItems(
        _ itemsToSend: [DiffReviewAnnotation],
        to target: DiffReviewAgentTarget,
        extraPrompt: String? = nil,
        clearExtraPromptOnSuccess: Bool = false
    ) {
        guard let prompt = DiffReviewAnnotationStore.formatBatchPrompt(
            itemsToSend,
            additionalPrompt: extraPrompt
        ) else { return }
        let sentCount = itemsToSend.count
        if DiffReviewAgentDelivery.send(prompt, to: target) {
            // Clear sent notes immediately — no resolved state or history retained after delivery.
            annotationStore.remove(ids: Set(itemsToSend.map(\.id)))
            if clearExtraPromptOnSuccess {
                additionalPrompt = ""
            }
            flashNotice(
                String(
                    format: String(localized: "Sent %lld review notes to %@"),
                    Int64(sentCount),
                    target.displayName
                ),
                isError: false
            )
        } else {
            DiffReviewAgentDelivery.copyToClipboard(prompt)
            flashNotice(
                String(localized: "Agent session ended — copied batch prompt to clipboard"),
                isError: true
            )
        }
    }

    private func copyBatchPrompt() {
        guard let prompt = DiffReviewAnnotationStore.formatBatchPrompt(
            pendingAnnotationsToSend,
            additionalPrompt: additionalPrompt
        ) else {
            return
        }
        DiffReviewAgentDelivery.copyToClipboard(prompt)
        flashNotice(String(localized: "Copied batch review prompt to clipboard"), isError: false)
    }

    private func flashNotice(_ message: String, isError: Bool) {
        deliveryNotice = message
        deliveryNoticeIsError = isError
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            deliveryNotice = nil
        }
    }
}
