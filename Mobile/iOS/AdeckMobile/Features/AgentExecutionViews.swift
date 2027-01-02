import SwiftUI
import UIKit

/// Bounded per-entry expansion cache shared across reused transcript cells so
/// recycling a cell into another entry never bleeds `@State` expansion toggles
/// while scrolling offscreen and back preserves the user's open cards.
@MainActor
final class TranscriptRowExpansionCache {
    static let shared = TranscriptRowExpansionCache()
    private static let maxEntries = 256

    private var flags: [String: Bool] = [:]
    private var insertionOrder: [String] = []

    func isExpanded(for key: String) -> Bool {
        guard !key.isEmpty else { return false }
        return flags[key] ?? false
    }

    func setExpanded(_ expanded: Bool, for key: String) {
        guard !key.isEmpty else { return }
        if !expanded {
            flags.removeValue(forKey: key)
            return
        }
        if flags[key] == nil {
            insertionOrder.append(key)
            if insertionOrder.count > Self.maxEntries {
                let overflow = insertionOrder.count - Self.maxEntries
                for oldKey in insertionOrder.prefix(overflow) {
                    flags.removeValue(forKey: oldKey)
                }
                insertionOrder.removeFirst(overflow)
            }
        }
        flags[key] = true
    }
}

/// Renders a single canonical chronological entry in a Codex-style thread timeline.
/// Both committed transcript blocks and provisional live hook snapshots flow through
/// this view so SwiftUI preserves view identity and never swaps prose X for Y.
struct CodexThreadEntryRow: View, Equatable {
    let entry: RenderedThreadEntry
    var displayMarkdownOverride: String? = nil
    var isRevealing: Bool = false
    var streamReveal: MobileResponseStreamRevealController? = nil
    var enableInPlaceMenu: Bool = true
    let workingDirectory: String?
    var diffLookup: RemoteAgentDiffLookup = .empty
    var suppressedFilePaths: Set<String> = []
    let onOpenFile: (String) -> Void
    var onOpenImagePaths: (([String], Int) -> Void)? = nil
    var onOpenOptimisticAttachments: ((String) -> Void)? = nil
    let onOpenDiff: (RemoteAgentCodeDiff, [RemoteAgentCodeDiff]) -> Void
    var onRetryOptimistic: ((String) -> Void)? = nil
    var onEditOptimistic: ((String) -> Void)? = nil
    var onDismissOptimistic: ((String) -> Void)? = nil
    var onSteerOptimistic: ((String) -> Void)? = nil

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entry == rhs.entry
            && lhs.displayMarkdownOverride == rhs.displayMarkdownOverride
            && lhs.isRevealing == rhs.isRevealing
            && (lhs.streamReveal === rhs.streamReveal)
            && lhs.enableInPlaceMenu == rhs.enableInPlaceMenu
            && lhs.workingDirectory == rhs.workingDirectory
            && lhs.diffLookup == rhs.diffLookup
            && lhs.suppressedFilePaths == rhs.suppressedFilePaths
    }

    var body: some View {
        switch entry.kind {
        case .userPrompt(let text):
            CodexUserPromptBubble(
                entryID: entry.id,
                text: text,
                enableInPlaceMenu: enableInPlaceMenu,
                onOpenImagePaths: onOpenImagePaths,
                onOpenFilePath: onOpenFile
            )

        case .optimisticUserPrompt(let id, let text, let attachmentCount, let state, let canSteer):
            VStack(alignment: .trailing, spacing: 5) {
                CodexUserPromptBubble(
                    entryID: entry.id,
                    text: text,
                    opacity: state == .sending ? 0.92 : 1.0,
                    isSending: state == .sending,
                    attachmentCount: attachmentCount,
                    enableInPlaceMenu: enableInPlaceMenu,
                    onOpenImagePaths: onOpenImagePaths,
                    onOpenFilePath: onOpenFile,
                    onTapAttachmentCount: onOpenOptimisticAttachments.map { handler in
                        { handler(id) }
                    }
                )
                switch state {
                case .sending, .sent:
                    EmptyView()
                case .terminalQueued:
                    if canSteer, let onSteerOptimistic {
                        Button {
                            onSteerOptimistic(id)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(String(localized: "Steer now"))
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            .foregroundStyle(Theme.accentForeground)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                Capsule().fill(Theme.accent.opacity(0.14))
                            )
                            .overlay(
                                Capsule().stroke(Theme.accent.opacity(0.35), lineWidth: 0.75)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                case .failed(let message):
                    HStack(spacing: 10) {
                        Label(
                            message.isEmpty ? String(localized: "Failed to send") : message,
                            systemImage: "exclamationmark.circle.fill"
                        )
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.danger)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)

                        if let onRetryOptimistic {
                            Button(String(localized: "Retry")) {
                                onRetryOptimistic(id)
                            }
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .buttonStyle(.plain)
                        }
                        if let onEditOptimistic {
                            Button(String(localized: "Edit")) {
                                onEditOptimistic(id)
                            }
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                            .buttonStyle(.plain)
                        }
                        if let onDismissOptimistic {
                            Button {
                                onDismissOptimistic(id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("Dismiss"))
                        }
                    }
                    .padding(.trailing, 4)
                }
            }

        case .assistantMessage(let text, let isLastInTurn, let duration, _):
            CodexAssistantProseView(
                entryID: entry.id,
                markdown: displayMarkdownOverride ?? text,
                copyMarkdown: text,
                streamReveal: streamReveal,
                enableInPlaceMenu: enableInPlaceMenu,
                workingDirectory: workingDirectory,
                isLastInTurn: isLastInTurn,
                showFooterActions: isLastInTurn && !isRevealing,
                duration: duration,
                diffLookup: diffLookup,
                suppressedFilePaths: suppressedFilePaths,
                onOpenFile: onOpenFile,
                onOpenDiff: onOpenDiff
            )

        case .toolGroup(let steps, let duration, let isRunning):
            CodexInlineToolGroupView(
                entryID: entry.id,
                steps: steps,
                duration: duration,
                isRunning: isRunning
            )

        case .changedFiles(let diffs):
            AgentChangedFilesCard(
                entryID: entry.id,
                diffs: diffs,
                onOpenDiff: onOpenDiff
            )

        case .taskChecklist(let checklist, let isSessionRunning):
            RemoteAgentChecklistCard(
                entryIdentity: entry.id,
                checklist: checklist,
                isSessionRunning: isSessionRunning
            )

        case .pendingReply:
            CodexPendingReplyRow()

        case .liveActivity(let toolName, let detail):
            CodexLiveActivityRow(toolName: toolName, detail: detail)
        }
    }
}

/// Extracts composer-injected local attachment lines (`Attached image:`,
/// `Attached video:`, `Attached file:`) from user prompt text so iOS Agent and
/// Bot user bubbles show tappable chips opening either the image lightbox or
/// the remote video/file previewer.
enum CodexUserPromptImageExtractor {
    private static let imagePrefixes: [String] = [
        "attached annotated image:",
        "attached annotated image：",
        "attached image:",
        "attached image：",
        "附加标注图片:",
        "附加标注图片：",
        "附加图片:",
        "附加图片：",
    ]

    private static let videoPrefixes: [String] = [
        "attached video:",
        "attached video：",
        "附加视频:",
        "附加视频：",
    ]

    private static let filePrefixes: [String] = [
        "attached file:",
        "attached file：",
        "附加文件:",
        "附加文件：",
    ]

    struct ExtractedAttachment: Equatable, Sendable {
        let path: String
        let kind: RemoteAttachmentKind
    }

    struct Result: Equatable, Sendable {
        let cleanedText: String
        let imagePaths: [String]
        let attachments: [ExtractedAttachment]

        init(cleanedText: String, imagePaths: [String], attachments: [ExtractedAttachment] = []) {
            self.cleanedText = cleanedText
            self.imagePaths = imagePaths
            self.attachments = attachments.isEmpty
                ? imagePaths.map { ExtractedAttachment(path: $0, kind: .image) }
                : attachments
        }
    }

    private final class CachedExtraction: @unchecked Sendable {
        let source: String
        let result: Result
        init(source: String, result: Result) {
            self.source = source
            self.result = result
        }
    }

    private nonisolated(unsafe) static let cache: NSCache<NSString, CachedExtraction> = {
        let cache = NSCache<NSString, CachedExtraction>()
        cache.countLimit = 256
        return cache
    }()

    /// O(N) fast check avoiding line-splitting and `lowercased()` allocations for
    /// 99% of user prompts that do not contain injected attachment prefixes.
    private static func mightContainAttachmentLine(_ text: String) -> Bool {
        // Every prefix contains ':' (0x3A) or '：' (UTF-8 EF BC 9A) AND a slash '/'.
        var hasColon = false
        var hasSlash = false
        for byte in text.utf8 {
            if byte == 0x3A || byte == 0xEF {
                hasColon = true
            } else if byte == 0x2F {
                hasSlash = true
            }
            if hasColon && hasSlash { break }
        }
        guard hasColon && hasSlash else { return false }
        return text.range(of: "attached ", options: .caseInsensitive) != nil
            || text.contains("附加")
    }

    static func extract(from text: String) -> Result {
        guard !text.isEmpty else { return Result(cleanedText: "", imagePaths: [], attachments: []) }
        guard mightContainAttachmentLine(text) else {
            return Result(cleanedText: text, imagePaths: [], attachments: [])
        }
        var hasher = Hasher()
        hasher.combine(text.utf8.count)
        hasher.combine(text)
        let cacheKey = "\(text.utf8.count):\(hasher.finalize())" as NSString
        if let hit = cache.object(forKey: cacheKey), hit.source == text {
            return hit.result
        }
        var keptLines: [Substring] = []
        var imagePaths: [String] = []
        var attachments: [ExtractedAttachment] = []
        var seen = Set<String>()

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if let extracted = parseAttachment(from: rawLine) {
                if seen.insert(extracted.path).inserted {
                    attachments.append(extracted)
                    if extracted.kind == .image {
                        imagePaths.append(extracted.path)
                    }
                }
                continue
            }
            keptLines.append(rawLine)
        }

        let result: Result
        if attachments.isEmpty {
            result = Result(cleanedText: text, imagePaths: [], attachments: [])
        } else {
            let cleaned = keptLines
                .map(String.init)
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            result = Result(cleanedText: cleaned, imagePaths: imagePaths, attachments: attachments)
        }
        cache.setObject(CachedExtraction(source: text, result: result), forKey: cacheKey)
        return result
    }

    private static func parseAttachment(from rawLine: Substring) -> ExtractedAttachment? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()

        let matchedKind: RemoteAttachmentKind
        let prefixLen: Int
        if let prefix = imagePrefixes.first(where: { lowered.hasPrefix($0) }) {
            matchedKind = .image
            prefixLen = prefix.count
        } else if let prefix = videoPrefixes.first(where: { lowered.hasPrefix($0) }) {
            matchedKind = .video
            prefixLen = prefix.count
        } else if let prefix = filePrefixes.first(where: { lowered.hasPrefix($0) }) {
            matchedKind = .file
            prefixLen = prefix.count
        } else {
            return nil
        }

        let remainderStart = trimmed.index(trimmed.startIndex, offsetBy: prefixLen)
        var rawPath = trimmed[remainderStart...].trimmingCharacters(in: .whitespacesAndNewlines)
        if (rawPath.hasPrefix("\"") && rawPath.hasSuffix("\"") && rawPath.count >= 2)
            || (rawPath.hasPrefix("'") && rawPath.hasSuffix("'") && rawPath.count >= 2) {
            rawPath = String(rawPath.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard rawPath.hasPrefix("/"), !rawPath.contains("\0") else { return nil }
        let filename = URL(fileURLWithPath: rawPath).lastPathComponent
        let classified = RemoteFileKind.classify(name: filename, isDir: false, mimeType: nil)
        if matchedKind == .image && classified != .image {
            return nil
        }
        let finalKind: RemoteAttachmentKind = switch matchedKind {
        case .image: .image
        case .video: .video
        case .file:
            classified == .video ? .video : (classified == .image ? .image : .file)
        }
        return ExtractedAttachment(path: rawPath, kind: finalKind)
    }
}

/// Right-aligned Codex-style neutral user message bubble.
struct CodexUserPromptBubble: View {
    var entryID: String = ""
    let text: String
    var opacity: Double = 1.0
    var isSending: Bool = false
    var attachmentCount: Int = 0
    var enableInPlaceMenu: Bool = true
    var onOpenImagePaths: (([String], Int) -> Void)? = nil
    var onOpenFilePath: ((String) -> Void)? = nil
    var onTapAttachmentCount: (() -> Void)? = nil

    @State private var expanded = false
    private static let collapsedLimit = 600

    private var expansionCacheKey: String {
        entryID.isEmpty ? "" : "prompt::\(entryID)"
    }

    var body: some View {
        let extracted = CodexUserPromptImageExtractor.extract(from: text)
        let bodyText = extracted.cleanedText
        let needsCollapse = bodyText.count > Self.collapsedLimit
        let displayed = (!needsCollapse || expanded)
            ? bodyText
            : String(bodyText.prefix(Self.collapsedLimit)) + "…"

        let bubble = VStack(alignment: .leading, spacing: 6) {
            if !extracted.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(extracted.attachments.enumerated()), id: \.offset) { idx, item in
                            let filename = URL(fileURLWithPath: item.path).lastPathComponent
                            let fileKind = RemoteFileKind.classify(name: filename, isDir: false, mimeType: nil)
                            let iconName: String = switch item.kind {
                            case .image: "photo.fill"
                            case .video: "film.fill"
                            case .file: fileKind.symbolName
                            }
                            let canOpen = item.kind == .image
                                ? (onOpenImagePaths != nil || onOpenFilePath != nil)
                                : (onOpenFilePath != nil)
                            Button {
                                if item.kind == .image,
                                   let onOpenImagePaths,
                                   let imgIdx = extracted.imagePaths.firstIndex(of: item.path) {
                                    onOpenImagePaths(extracted.imagePaths, imgIdx)
                                } else {
                                    onOpenFilePath?(item.path)
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: iconName)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(
                                            item.kind == .file ? fileKind.accentColor : Theme.accentForeground
                                        )
                                    Text("#\(idx + 1)")
                                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(Theme.accentForeground)
                                    Text(filename)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(Theme.textPrimary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(maxWidth: 150, alignment: .leading)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(Theme.surfaceRaised.opacity(0.9), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(Theme.accent.opacity(0.32), lineWidth: 0.75)
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(!canOpen)
                        }
                    }
                }
            } else if attachmentCount > 0 {
                let badge = HStack(spacing: 5) {
                    Image(systemName: "paperclip")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(onTapAttachmentCount != nil ? Theme.accentForeground : Theme.textSecondary)
                    Text(attachmentCount == 1
                         ? String(localized: "1 attachment")
                         : String(format: String(localized: "%lld attachments"), Int64(attachmentCount)))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(onTapAttachmentCount != nil ? Theme.textPrimary : Theme.textSecondary)
                }
                if let onTapAttachmentCount {
                    Button(action: onTapAttachmentCount) {
                        badge
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Theme.surfaceRaised.opacity(0.9), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Theme.accent.opacity(0.32), lineWidth: 0.75)
                            )
                    }
                    .buttonStyle(.plain)
                } else {
                    badge
                }
            }

            if !displayed.isEmpty {
                Text(displayed)
                    .font(.system(size: 14.5))
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if needsCollapse {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        expanded.toggle()
                        TranscriptRowExpansionCache.shared.setExpanded(expanded, for: expansionCacheKey)
                    }
                } label: {
                    Text(expanded ? "Show Less" : "Show More")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.userBubble.opacity(opacity))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Theme.hairline, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(alignment: .leading) {
            if isSending {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.85)
                    .tint(Theme.textTertiary)
                    .offset(x: -24)
                    .accessibilityLabel(Text("Sending…"))
            }
        }

        VStack(alignment: .trailing, spacing: 6) {
            if enableInPlaceMenu {
                bubble.inPlaceMessageMenu(
                    copyText: text,
                    isMarkdown: false
                )
            } else {
                bubble
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 44)
        .onAppear {
            let cached = TranscriptRowExpansionCache.shared.isExpanded(for: expansionCacheKey)
            if expanded != cached {
                expanded = cached
            }
        }
        .onChange(of: entryID) { _, _ in
            expanded = TranscriptRowExpansionCache.shared.isExpanded(for: expansionCacheKey)
        }
    }
}

/// Borderless Codex-style assistant prose rendered directly on the canvas background.
struct CodexAssistantProseView: View {
    var entryID: String = ""
    let markdown: String
    var copyMarkdown: String? = nil
    var streamReveal: MobileResponseStreamRevealController? = nil
    var enableInPlaceMenu: Bool = true
    let workingDirectory: String?
    var isLastInTurn: Bool = false
    let showFooterActions: Bool
    let duration: Double?
    var diffLookup: RemoteAgentDiffLookup = .empty
    var suppressedFilePaths: Set<String> = []
    let onOpenFile: (String) -> Void
    var onOpenDiff: ((RemoteAgentCodeDiff, [RemoteAgentCodeDiff]) -> Void)? = nil

    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    private var effectiveCopyText: String {
        copyMarkdown ?? markdown
    }

    private func resolvedStreamDisplay() -> (markdown: String, isRevealing: Bool) {
        guard let streamReveal,
              !entryID.isEmpty,
              streamReveal.activeBlockID == entryID else {
            return (markdown, false)
        }
        // Only the single active streaming cell observes `activeRevealedChars` at 30 Hz.
        let revealedChars = streamReveal.activeRevealedChars
        let fullText = effectiveCopyText
        guard revealedChars < fullText.count else {
            return (fullText, false)
        }
        let prefix = MobileResponseStreamRevealController.safeMarkdownPrefix(
            fullText,
            maxChars: revealedChars
        )
        return (prefix, true)
    }

    var body: some View {
        let stream = resolvedStreamDisplay()
        let richView = RichMarkdownView(
            markdown: stream.markdown,
            workingDirectory: workingDirectory,
            fontSize: 15,
            enableInlineTextSelection: false,
            isStreaming: stream.isRevealing,
            diffLookup: diffLookup,
            suppressedFilePaths: suppressedFilePaths,
            onOpenFile: onOpenFile,
            onOpenDiff: onOpenDiff
        )
        VStack(alignment: .leading, spacing: 8) {
            if enableInPlaceMenu {
                richView.inPlaceMessageMenu(
                    copyText: effectiveCopyText,
                    isMarkdown: true,
                    onCopied: {
                        markCopiedFeedback()
                    }
                )
            } else {
                richView
            }

            if showFooterActions && !stream.isRevealing {
                HStack(spacing: 12) {
                    Button {
                        copyResponse()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            Text(copied ? "Copied" : "Copy")
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(copied ? Theme.success : Theme.textTertiary)
                    }
                    .buttonStyle(.plain)

                    if let duration, duration >= 0.5 {
                        Text(CodexInlineToolGroupView.formatDuration(duration))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.textTertiary)
                    }

                    Spacer()
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private func copyResponse() {
        UIPasteboard.general.string = effectiveCopyText
        MobileHaptics.success()
        markCopiedFeedback()
    }

    private func markCopiedFeedback() {
        copied = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// Minimal inline Codex tool-group disclosure row with an expandable vertical rail.
struct CodexInlineToolGroupView: View {
    var entryID: String = ""
    let steps: [RemoteAgentToolStep]
    let duration: Double?
    let isRunning: Bool

    @State private var isExpanded = false
    @State private var showAllSteps = false

    private static let initialVisibleSteps = 10

    private var expansionCacheKey: String {
        entryID.isEmpty ? "" : "tools::\(entryID)"
    }

    private var summaryText: String {
        var counts = (thinking: 0, commands: 0, reads: 0, searches: 0, edits: 0, other: 0)
        for tool in steps {
            switch tool.category {
            case "thinking": counts.thinking += 1
            case "command": counts.commands += 1
            case "read": counts.reads += 1
            case "search": counts.searches += 1
            case "edit": counts.edits += 1
            default: counts.other += 1
            }
        }
        var parts: [String] = []
        if counts.commands > 0 {
            parts.append(counts.commands == 1
                ? String(localized: "1 command")
                : String(format: String(localized: "%lld commands"), Int64(counts.commands)))
        }
        if counts.reads > 0 {
            parts.append(counts.reads == 1
                ? String(localized: "1 read")
                : String(format: String(localized: "%lld reads"), Int64(counts.reads)))
        }
        if counts.searches > 0 {
            parts.append(counts.searches == 1
                ? String(localized: "1 search")
                : String(format: String(localized: "%lld searches"), Int64(counts.searches)))
        }
        if counts.edits > 0 {
            parts.append(counts.edits == 1
                ? String(localized: "1 edit")
                : String(format: String(localized: "%lld edits"), Int64(counts.edits)))
        }
        if parts.isEmpty {
            let nonThinkingCount = steps.count - counts.thinking
            if nonThinkingCount > 0 {
                parts.append(nonThinkingCount == 1
                    ? String(localized: "1 step")
                    : String(format: String(localized: "%lld steps"), Int64(nonThinkingCount)))
            } else if counts.thinking > 0 {
                parts.append(String(localized: "Thought"))
            }
        }
        let activity = parts.joined(separator: ", ")

        if isRunning {
            if let runningStep = steps.last(where: { $0.category != "thinking" && $0.status == "running" })
                ?? steps.last(where: { $0.category != "thinking" }) {
                let label = runningStep.subtitle?.isEmpty == false
                    ? "\(runningStep.title) · \(runningStep.subtitle!)"
                    : runningStep.title
                return activity.isEmpty ? label : "\(label) (\(activity))"
            }
            let working = counts.thinking > 0
                ? String(localized: "Thinking…")
                : String(localized: "Working…")
            return activity.isEmpty || counts.thinking > 0 ? working : "\(working) · \(activity)"
        }
        if let duration, duration >= 0.5 {
            let formatted = Self.formatDuration(duration)
            let worked = String(format: String(localized: "Worked for %@"), formatted)
            return activity.isEmpty ? worked : "\(worked) · \(activity)"
        }
        if !activity.isEmpty {
            return activity
        }
        return steps.count == 1
            ? String(localized: "1 step")
            : String(format: String(localized: "%lld steps"), Int64(steps.count))
    }

    var body: some View {
        let visibleSteps: ArraySlice<RemoteAgentToolStep> = (showAllSteps || steps.count <= Self.initialVisibleSteps)
            ? steps[...]
            : steps.prefix(Self.initialVisibleSteps)
        let hiddenCount = max(0, steps.count - visibleSteps.count)

        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    isExpanded.toggle()
                    TranscriptRowExpansionCache.shared.setExpanded(isExpanded, for: expansionCacheKey)
                }
            } label: {
                HStack(spacing: 7) {
                    if isRunning {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(Theme.textSecondary)
                    } else {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                            .frame(width: 12)
                    }
                    Text(summaryText)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if isRunning {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                HStack(alignment: .top, spacing: 10) {
                    Rectangle()
                        .fill(Theme.rail)
                        .frame(width: 1.5)
                        .padding(.leading, 5)
                        .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(visibleSteps) { step in
                            CodexToolStepRow(tool: step)
                        }
                        if hiddenCount > 0 || (showAllSteps && steps.count > Self.initialVisibleSteps) {
                            Button {
                                withAnimation(.easeOut(duration: 0.14)) {
                                    showAllSteps.toggle()
                                }
                            } label: {
                                Text(
                                    showAllSteps
                                        ? String(localized: "Show Less")
                                        : String(format: String(localized: "Show %lld more steps"), Int64(hiddenCount))
                                )
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Theme.textSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Theme.surface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(Theme.hairline, lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, 2)
                .transition(.opacity)
            }
        }
        .onAppear {
            let cached = TranscriptRowExpansionCache.shared.isExpanded(for: expansionCacheKey)
            if isExpanded != cached {
                isExpanded = cached
            }
        }
        .onChange(of: entryID) { _, _ in
            isExpanded = TranscriptRowExpansionCache.shared.isExpanded(for: expansionCacheKey)
            showAllSteps = false
        }
    }

    static func formatDuration(_ seconds: Double) -> String {
        let total = max(1, Int(seconds.rounded()))
        return Duration.seconds(total).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }
}

private struct CodexToolStepRow: View {
    let tool: RemoteAgentToolStep
    @State private var expanded = false

    private var isThinking: Bool {
        tool.category == "thinking"
    }

    private var iconName: String {
        switch tool.category {
        case "thinking": "brain"
        case "command": "terminal"
        case "read": "doc.text"
        case "search": "magnifyingglass"
        case "edit": "pencil"
        default: "wrench"
        }
    }

    private var statusColor: Color {
        switch tool.status {
        case "failed": Theme.danger
        case "running": Theme.warning
        default: Theme.textTertiary
        }
    }

    private var hasDetails: Bool {
        tool.input.hasNonWhitespaceContent
            || (tool.output?.hasNonWhitespaceContent == true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard hasDetails else { return }
                withAnimation(.easeOut(duration: 0.14)) {
                    expanded.toggle()
                }
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: iconName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(statusColor)
                        .frame(width: 18)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(isThinking ? String(localized: "Thought") : tool.title)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        if let subtitle = tool.subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.system(size: 11, design: isThinking ? .default : .monospaced))
                                .foregroundStyle(Theme.textTertiary)
                                .lineLimit(1)
                                .truncationMode(isThinking ? .tail : .middle)
                        }
                    }

                    Spacer(minLength: 4)

                    if tool.status == "running" {
                        ProgressView().controlSize(.mini).tint(Theme.textSecondary)
                    } else if tool.status == "failed" {
                        Circle()
                            .fill(Theme.danger)
                            .frame(width: 6, height: 6)
                    }

                    if hasDetails {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if isThinking {
                        let thoughtText = tool.input.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !thoughtText.isEmpty {
                            Text(thoughtText)
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.textSecondary)
                                .lineSpacing(3)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                                .padding(9)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Theme.codeBg)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(Theme.hairline, lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    } else {
                        if tool.input.hasNonWhitespaceContent {
                            CodexToolDetailBlock(label: String(localized: "Input"), text: tool.input)
                        }
                        if let output = tool.output, output.hasNonWhitespaceContent {
                            CodexToolDetailBlock(label: String(localized: "Output"), text: output)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }
        }
        .background(Theme.surface)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Theme.hairline, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

private struct CodexToolDetailBlock: View {
    let label: String
    let text: String

    @State private var showFull = false
    private static let previewByteLimit = 8_192

    private var isTruncated: Bool {
        !showFull && text.utf8.count > Self.previewByteLimit
    }

    private var displayedText: String {
        guard isTruncated else { return text }
        let utf8 = text.utf8
        let target = utf8.index(utf8.startIndex, offsetBy: Self.previewByteLimit, limitedBy: utf8.endIndex) ?? utf8.endIndex
        let safeIndex = target.samePosition(in: text) ?? text.index(before: target)
        return String(text[..<safeIndex]) + "\n…"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Theme.textTertiary)
                    .textCase(.uppercase)
                Spacer(minLength: 4)
                if isTruncated {
                    Button(String(localized: "Show full output")) {
                        showFull = true
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.accentForeground)
                    .buttonStyle(.plain)
                }
            }
            ScrollView([.vertical, .horizontal], showsIndicators: true) {
                Text(displayedText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.codeText)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 170)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.codeBg)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Theme.hairline, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// Subtle animated three-dot wave (`• • •`) rendered in the assistant reply slot
/// immediately after optimistic submission so transitioning into Thinking / streaming
/// keeps identical geometry with zero layout jump.
struct CodexTypingDotsView: View {
    var dotSize: CGFloat = 6
    var spacing: CGFloat = 5
    var tint: Color = Theme.textSecondary

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: spacing) {
                ForEach(0..<3, id: \.self) { index in
                    let wave = sin(t * (.pi * 2.0 / 1.05) - Double(index) * 0.72)
                    let lift = max(0, wave)
                    Circle()
                        .fill(tint)
                        .frame(width: dotSize, height: dotSize)
                        .opacity(0.32 + 0.63 * lift)
                        .offset(y: -2.4 * lift)
                }
            }
        }
        .accessibilityLabel(Text("Thinking…"))
    }
}

/// Reply-slot typing placeholder rendered immediately after optimistic send before
/// the host reports active Thinking / tool activity.
struct CodexPendingReplyRow: View {
    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            CodexTypingDotsView()
        }
        .frame(minHeight: 24, alignment: .leading)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Minimal inline pulsing indicator shown while an agent is actively thinking.
struct CodexLiveActivityRow: View {
    let toolName: String
    let detail: String?

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            ProgressView()
                .controlSize(.mini)
                .tint(Theme.textSecondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(toolName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(2)
                }
            }
        }
        .frame(minHeight: 24, alignment: .leading)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Orca-inspired elevated in-thread card for pending permissions and questions
/// so the user can respond without leaving the active Codex thread.
struct CodexInlinePromptCard: View {
    let prompt: RemoteAgentPrompt
    let busy: Bool
    let resolve: (String, String?) -> Void

    @State private var answer = ""
    @FocusState private var answerFocused: Bool

    private var trimmedAnswer: String {
        answer.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: prompt.kind == .permission ? "shield.lefthalf.filled" : "questionmark.bubble.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.attention)
                Text(prompt.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Text(prompt.kind == .permission ? "Approval" : "Question")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Theme.attention)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Theme.attention.opacity(0.14))
                        .clipShape(Capsule())
                }
            }

            if !prompt.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ScrollView(.vertical) {
                    Text(prompt.detail)
                        .font(.system(size: 12, design: prompt.kind == .permission ? .monospaced : .default))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 90)
                .padding(8)
                .background(Theme.codeBg)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if prompt.kind == .permission {
                HStack(spacing: 8) {
                    Button(role: .destructive) {
                        resolve("deny", nil)
                    } label: {
                        Text("Deny")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Theme.danger)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Theme.danger.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        resolve("always", nil)
                    } label: {
                        Text("Always")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Theme.surfaceRaised)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        resolve("allow", nil)
                    } label: {
                        Text("Allow Once")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Theme.primaryActionForeground)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 7)
                            .background(Theme.primaryActionFill)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else if !prompt.is_secret {
                if !prompt.options.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(prompt.options, id: \.self) { option in
                                Button {
                                    resolve("answer", option)
                                } label: {
                                    Text(option)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(Theme.textPrimary)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(Theme.surfaceRaised)
                                        .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                HStack(spacing: 8) {
                    TextField("Answer", text: $answer)
                        .font(.system(size: 13.5))
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(Theme.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Theme.border, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .focused($answerFocused)
                        .submitLabel(.send)
                        .onSubmit { submitAnswer() }

                    Button {
                        submitAnswer()
                    } label: {
                        Text("Send")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Theme.primaryActionForeground)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(trimmedAnswer.isEmpty ? Theme.surfaceRaised : Theme.primaryActionFill)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(trimmedAnswer.isEmpty)
                }
            } else {
                Label("Answer this secret question on your remote host.", systemImage: "lock.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.warning)
            }
        }
        .padding(13)
        .background(Theme.answerCardSurface)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.answerCardBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .disabled(busy)
        .opacity(busy ? 0.65 : 1.0)
    }

    private func submitAnswer() {
        let value = trimmedAnswer
        guard !value.isEmpty, !busy else { return }
        answerFocused = false
        resolve("answer", value)
    }
}

/// Interactive multi-question card sourced directly from `AdeckDaemon`'s canonical
/// `pending_question` payload (`ask_question` / `AskUserQuestion` / `request_user_input`),
/// allowing iOS users to inspect every question & option and submit answers back to the
/// live terminal TUI picker without losing options or dropping into raw terminal typing.
struct CodexPendingQuestionCard: View {
    let pendingQuestion: RemoteAgentPendingQuestion
    let busy: Bool
    var errorMessage: String? = nil
    let onOpenTerminal: (() -> Void)?
    let onSubmit: ([RemoteTerminalQuestionAnswerPayload]) -> Void

    @State private var activeIndex = 0
    @State private var selectedByQuestion: [Int: Set<Int>] = [:]
    @State private var customTextByQuestion: [Int: String] = [:]
    @State private var customActiveByQuestion: Set<Int> = []
    @FocusState private var customFieldFocused: Bool

    private var items: [RemoteAgentPendingQuestionItem] { pendingQuestion.items }

    private var currentItem: RemoteAgentPendingQuestionItem? {
        guard activeIndex >= 0, activeIndex < items.count else { return items.first }
        return items[activeIndex]
    }

    private func isQuestionAnswered(_ index: Int) -> Bool {
        let chosen = selectedByQuestion[index] ?? []
        let custom = (customTextByQuestion[index] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !chosen.isEmpty || !custom.isEmpty
    }

    private var answeredCount: Int {
        (0..<items.count).filter { isQuestionAnswered($0) }.count
    }

    private var canSubmit: Bool {
        !items.isEmpty && answeredCount == items.count && !busy
    }

    var body: some View {
        if let item = currentItem {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "questionmark.bubble.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.attention)
                    Text(
                        items.count > 1
                            ? String(format: String(localized: "Questions (%lld/%lld)"), Int64(activeIndex + 1), Int64(items.count))
                            : (item.header ?? String(localized: "Question"))
                    )
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    Spacer(minLength: 4)
                    if let onOpenTerminal {
                        Button {
                            onOpenTerminal()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "terminal")
                                    .font(.system(size: 10.5, weight: .medium))
                                Text("Terminal")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(Theme.accentForeground)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(Theme.accent.opacity(0.14))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    if busy {
                        ProgressView().controlSize(.small)
                    }
                }

                if items.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(items.enumerated()), id: \.offset) { idx, q in
                                let answered = isQuestionAnswered(idx)
                                let isActive = idx == activeIndex
                                Button {
                                    customFieldFocused = false
                                    activeIndex = idx
                                } label: {
                                    HStack(spacing: 4) {
                                        if answered {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.system(size: 10))
                                                .foregroundStyle(Theme.success)
                                        }
                                        Text(q.header ?? "\(idx + 1)")
                                            .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(isActive ? Theme.accentForeground : Theme.textSecondary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(isActive ? Theme.accent.opacity(0.16) : Theme.surfaceRaised)
                                    .overlay(
                                        Capsule().stroke(
                                            isActive ? Theme.accent.opacity(0.45) : Theme.border,
                                            lineWidth: 1
                                        )
                                    )
                                    .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                Text(item.question)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(item.options.enumerated()), id: \.offset) { optIdx, opt in
                            let selected = (selectedByQuestion[activeIndex] ?? []).contains(optIdx)
                            Button {
                                toggleOption(optIdx, for: activeIndex, isMultiSelect: item.is_multi_select)
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: item.is_multi_select
                                        ? (selected ? "checkmark.square.fill" : "square")
                                        : (selected ? "largecircle.fill.circle" : "circle"))
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(selected ? Theme.accentForeground : Theme.textTertiary)
                                        .padding(.top, 1)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(opt.label)
                                            .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                                            .foregroundStyle(Theme.textPrimary)
                                            .multilineTextAlignment(.leading)
                                            .fixedSize(horizontal: false, vertical: true)
                                        if let desc = opt.description, !desc.isEmpty {
                                            Text(desc)
                                                .font(.system(size: 11))
                                                .foregroundStyle(Theme.textSecondary)
                                                .multilineTextAlignment(.leading)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(selected ? Theme.accent.opacity(0.14) : Theme.surface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(selected ? Theme.accent.opacity(0.45) : Theme.border, lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }

                        // Optional custom free-text ("Other") row — or direct input
                        // when the question has no predefined options (e.g. Gemini `type: "text"`).
                        let isPureFreeText = item.options.isEmpty
                        let otherActive = isPureFreeText
                            || customActiveByQuestion.contains(activeIndex)
                            || !(customTextByQuestion[activeIndex] ?? "").isEmpty
                        VStack(alignment: .leading, spacing: 6) {
                            if !isPureFreeText {
                                Button {
                                    if otherActive && (customTextByQuestion[activeIndex] ?? "").isEmpty {
                                        customActiveByQuestion.remove(activeIndex)
                                    } else {
                                        customActiveByQuestion.insert(activeIndex)
                                        if !item.is_multi_select {
                                            selectedByQuestion[activeIndex] = []
                                        }
                                        customFieldFocused = true
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: otherActive ? "pencil.circle.fill" : "pencil.circle")
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundStyle(otherActive ? Theme.accentForeground : Theme.textTertiary)
                                        Text("Other…")
                                            .font(.system(size: 12.5, weight: otherActive ? .semibold : .regular))
                                            .foregroundStyle(Theme.textPrimary)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(otherActive ? Theme.accent.opacity(0.12) : Theme.surface)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .stroke(otherActive ? Theme.accent.opacity(0.4) : Theme.border, lineWidth: 1)
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }

                            if otherActive {
                                TextField(
                                    isPureFreeText
                                        ? String(localized: "Type your answer…")
                                        : String(localized: "Type custom answer…"),
                                    text: Binding(
                                        get: { customTextByQuestion[activeIndex] ?? "" },
                                        set: { newValue in
                                            customTextByQuestion[activeIndex] = newValue
                                            if !item.is_multi_select && !newValue.isEmpty {
                                                selectedByQuestion[activeIndex] = []
                                            }
                                        }
                                    )
                                )
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(Theme.surface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .stroke(Theme.accent.opacity(0.45), lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                .focused($customFieldFocused)
                                .submitLabel(activeIndex + 1 < items.count ? .next : .done)
                                .onSubmit {
                                    customFieldFocused = false
                                    if activeIndex + 1 < items.count && !isQuestionAnswered(activeIndex + 1) {
                                        activeIndex += 1
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 220)

                if let errorMessage, !errorMessage.isEmpty {
                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.warning)
                        Text(errorMessage)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        if let onOpenTerminal {
                            Button {
                                onOpenTerminal()
                            } label: {
                                Text(String(localized: "Open Terminal"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Theme.primaryActionForeground)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Theme.primaryActionFill)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Theme.warning.opacity(0.12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Theme.warning.opacity(0.35), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                HStack(spacing: 8) {
                    if items.count > 1 {
                        Button {
                            customFieldFocused = false
                            activeIndex = max(0, activeIndex - 1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(activeIndex > 0 ? Theme.textPrimary : Theme.textTertiary)
                                .frame(width: 28, height: 28)
                                .background(Theme.surfaceRaised)
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(activeIndex == 0)

                        Button {
                            customFieldFocused = false
                            activeIndex = min(items.count - 1, activeIndex + 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(activeIndex + 1 < items.count ? Theme.textPrimary : Theme.textTertiary)
                                .frame(width: 28, height: 28)
                                .background(Theme.surfaceRaised)
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(activeIndex + 1 >= items.count)
                    } else {
                        Text(
                            item.options.isEmpty
                                ? String(localized: "Type your answer")
                                : (item.is_multi_select ? String(localized: "Select one or more") : String(localized: "Select one"))
                        )
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textTertiary)
                    }

                    Spacer()

                    Button {
                        submitAllAnswers()
                    } label: {
                        Text(
                            items.count > 1
                                ? String(format: String(localized: "Submit (%lld/%lld)"), Int64(answeredCount), Int64(items.count))
                                : String(localized: "Submit")
                        )
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(canSubmit ? Theme.primaryActionForeground : Theme.textTertiary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(canSubmit ? Theme.primaryActionFill : Theme.surfaceRaised)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmit)
                }
            }
            .padding(13)
            .background(Theme.answerCardSurface)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Theme.answerCardBorder, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
            .disabled(busy)
            .opacity(busy ? 0.65 : 1.0)
            .onChange(of: pendingQuestion.tool_id) { _, _ in
                activeIndex = 0
                selectedByQuestion = [:]
                customTextByQuestion = [:]
                customActiveByQuestion = []
            }
        }
    }

    private func toggleOption(_ optionIndex: Int, for questionIndex: Int, isMultiSelect: Bool) {
        if isMultiSelect {
            var set = selectedByQuestion[questionIndex] ?? []
            if set.contains(optionIndex) {
                set.remove(optionIndex)
            } else {
                set.insert(optionIndex)
            }
            selectedByQuestion[questionIndex] = set
        } else {
            selectedByQuestion[questionIndex] = [optionIndex]
            customTextByQuestion[questionIndex] = ""
            customActiveByQuestion.remove(questionIndex)
            customFieldFocused = false
            // Auto-advance to the next unanswered question in a multi-question prompt.
            if questionIndex + 1 < items.count && !isQuestionAnswered(questionIndex + 1) {
                activeIndex = questionIndex + 1
            }
        }
    }

    private func submitAllAnswers() {
        guard canSubmit else { return }
        customFieldFocused = false
        let payload: [RemoteTerminalQuestionAnswerPayload] = items.enumerated().map { idx, item in
            let indices = Array(selectedByQuestion[idx] ?? []).sorted()
            let labels = indices.compactMap { optIdx in
                (optIdx >= 0 && optIdx < item.options.count) ? item.options[optIdx].label : nil
            }
            let custom = (customTextByQuestion[idx] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return RemoteTerminalQuestionAnswerPayload(
                optionIndices: indices,
                selectedLabels: labels,
                customText: custom.isEmpty ? nil : custom,
                isMultiSelect: item.is_multi_select,
                optionCount: item.options.count
            )
        }
        onSubmit(payload)
    }
}

/// Compact inline approval / reply card for open AdeckDaemon Bot attentions on iOS.
struct BotInlineAttentionCard: View {
    let attention: RemoteBotAttention
    let busy: Bool
    let onResolve: (Bool, String?) -> Void

    @State private var showingReply = false
    @State private var replyText = ""

    private var isQuestion: Bool {
        attention.kind.lowercased().contains("ask") || attention.kind.lowercased().contains("question")
    }

    private var presetOptions: [String] {
        attention.normalizedOptions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: isQuestion ? "questionmark.bubble.fill" : "exclamationmark.shield.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Theme.attention)
                Text(attention.title.isEmpty ? String(localized: "Pending approval") : attention.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if busy {
                    ProgressView().controlSize(.small)
                }
            }

            if let detail = attention.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Theme.codeBg)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if !presetOptions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(presetOptions.enumerated()), id: \.offset) { idx, option in
                        Button {
                            MobileHaptics.light()
                            replyText = ""
                            showingReply = false
                            onResolve(true, option)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.turn.down.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Theme.accentForeground)
                                Text(option)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(Theme.textPrimary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Theme.surface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Theme.accent.opacity(0.32), lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("bot-attention-option-\(idx)")
                    }
                }
            }

            if showingReply || isQuestion {
                HStack(spacing: 8) {
                    TextField(String(localized: "Answer"), text: $replyText)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(Theme.border, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

                    Button {
                        let trimmed = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        replyText = ""
                        showingReply = false
                        onResolve(true, trimmed)
                    } label: {
                        Text("Send")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.primaryActionForeground)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Theme.primaryActionFill)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
                }
            } else {
                HStack(spacing: 8) {
                    Button(role: .destructive) {
                        onResolve(false, nil)
                    } label: {
                        Text("Deny")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.danger)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Theme.danger.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        showingReply = true
                    } label: {
                        Text("Reply")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Theme.surfaceRaised)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        onResolve(true, nil)
                    } label: {
                        Text("Allow")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.primaryActionForeground)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Theme.primaryActionFill)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(Theme.answerCardSurface)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Theme.answerCardBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .disabled(busy)
        .opacity(busy ? 0.65 : 1.0)
    }
}

/// Crisp Mac-aligned monospace extension / symbol badge (e.g. `SW`, `RS`, `ZG`, `MD`).
struct RemoteFileBadgeView: View {
    let filename: String

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let badge = RemoteFileTypeBadge.badge(for: filename, isDark: colorScheme == .dark)
        let color = Color(
            red: Double((badge.rgb >> 16) & 0xFF) / 255.0,
            green: Double((badge.rgb >> 8) & 0xFF) / 255.0,
            blue: Double(badge.rgb & 0xFF) / 255.0
        )
        Group {
            switch badge.content {
            case .monogram(let text):
                Text(text)
                    .font(.system(size: text.count >= 3 ? 8.5 : 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            case .symbol(let symbolName):
                Image(systemName: symbolName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(color)
            }
        }
        .frame(width: 22, alignment: .center)
    }
}

struct AgentChangedFilesCard: View {
    var entryID: String = ""
    let diffs: [RemoteAgentCodeDiff]
    let onOpenDiff: (RemoteAgentCodeDiff, [RemoteAgentCodeDiff]) -> Void

    @State private var showAll = false
    private static let collapsedLimit = 6

    private var expansionCacheKey: String {
        entryID.isEmpty ? "" : "diffs::\(entryID)"
    }

    private var visibleDiffs: [RemoteAgentCodeDiff] {
        showAll || diffs.count <= Self.collapsedLimit
            ? diffs
            : Array(diffs.prefix(Self.collapsedLimit))
    }

    private var totalAdditions: Int { diffs.reduce(0) { $0 + $1.additions } }
    private var totalDeletions: Int { diffs.reduce(0) { $0 + $1.deletions } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(diffs.count == 1
                    ? String(localized: "1 file changed")
                    : String(format: String(localized: "%lld files changed"), Int64(diffs.count)))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                HStack(spacing: 5) {
                    if totalAdditions > 0 || totalDeletions == 0 {
                        Text("+\(totalAdditions)")
                            .foregroundStyle(Theme.diffAdded)
                    }
                    if totalDeletions > 0 {
                        Text("−\(totalDeletions)")
                            .foregroundStyle(Theme.diffRemoved)
                    }
                }
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))

                Spacer(minLength: 6)

                if let first = diffs.first {
                    Button {
                        onOpenDiff(first, diffs)
                    } label: {
                        HStack(spacing: 3.5) {
                            Text(String(localized: "View diff"))
                                .font(.system(size: 11.5, weight: .medium))
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Theme.surfaceRaised)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Theme.surfaceRaised.opacity(0.55))

            Rectangle().fill(Theme.hairline).frame(height: 1)

            ForEach(Array(visibleDiffs.enumerated()), id: \.element.id) { index, diff in
                Button {
                    onOpenDiff(diff, diffs)
                } label: {
                    HStack(spacing: 8) {
                        RemoteFileBadgeView(filename: diff.filename)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(diff.filename)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            if !diff.directoryDisplay.isEmpty {
                                Text(diff.directoryDisplay)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(Theme.textTertiary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                        }
                        Spacer(minLength: 6)
                        if diff.isDeleted && diff.additions == 0 && diff.deletions == 0 {
                            Text(String(localized: "Deleted"))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Theme.diffRemoved)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Theme.diffRemoved.opacity(0.12))
                                .clipShape(Capsule())
                        } else {
                            HStack(spacing: 5) {
                                if diff.additions > 0 {
                                    Text("+\(diff.additions)")
                                        .foregroundStyle(Theme.diffAdded)
                                }
                                if diff.deletions > 0 {
                                    Text("−\(diff.deletions)")
                                        .foregroundStyle(Theme.diffRemoved)
                                }
                            }
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if index < visibleDiffs.count - 1 {
                    Rectangle()
                        .fill(Theme.hairline)
                        .frame(height: 1)
                        .padding(.leading, 42)
                }
            }

            if diffs.count > Self.collapsedLimit {
                Rectangle().fill(Theme.hairline).frame(height: 1)
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        showAll.toggle()
                        TranscriptRowExpansionCache.shared.setExpanded(showAll, for: expansionCacheKey)
                    }
                } label: {
                    Text(showAll
                        ? String(localized: "Show Less")
                        : String(format: String(localized: "Show %lld more files"), Int64(diffs.count - Self.collapsedLimit)))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
            }
        }
        .background(Theme.surface)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onAppear {
            let cached = TranscriptRowExpansionCache.shared.isExpanded(for: expansionCacheKey)
            if showAll != cached {
                showAll = cached
            }
        }
        .onChange(of: entryID) { _, _ in
            showAll = TranscriptRowExpansionCache.shared.isExpanded(for: expansionCacheKey)
        }
    }
}

struct RemoteCodeDiffSheet: View {
    let diff: RemoteAgentCodeDiff
    var allDiffs: [RemoteAgentCodeDiff] = []
    let workingDirectory: String?
    let onOpenFile: (String) -> Void
    var onSendFeedback: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var selectedDiffID: String

    init(
        diff: RemoteAgentCodeDiff,
        allDiffs: [RemoteAgentCodeDiff] = [],
        workingDirectory: String?,
        onOpenFile: @escaping (String) -> Void,
        onSendFeedback: ((String) -> Void)? = nil
    ) {
        self.diff = diff
        self.allDiffs = allDiffs
        self.workingDirectory = workingDirectory
        self.onOpenFile = onOpenFile
        self.onSendFeedback = onSendFeedback
        _selectedDiffID = State(initialValue: diff.id)
    }

    private var fileList: [RemoteAgentCodeDiff] {
        if allDiffs.isEmpty {
            return [diff]
        }
        if allDiffs.contains(where: { $0.id == diff.id }) {
            return allDiffs
        }
        return [diff] + allDiffs
    }

    private var activeDiff: RemoteAgentCodeDiff {
        fileList.first(where: { $0.id == selectedDiffID }) ?? diff
    }

    private var resolvedFilePath: String? {
        if activeDiff.file_path.hasPrefix("/") {
            return URL(fileURLWithPath: activeDiff.file_path).standardizedFileURL.path
        }
        guard let workingDirectory, workingDirectory.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: workingDirectory, isDirectory: true)
            .appendingPathComponent(activeDiff.file_path)
            .standardizedFileURL.path
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                VStack(spacing: 0) {
                    if fileList.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(fileList) { item in
                                    let isSelected = item.id == activeDiff.id
                                    Button {
                                        selectedDiffID = item.id
                                    } label: {
                                        HStack(spacing: 5) {
                                            RemoteFileBadgeView(filename: item.filename)
                                            Text(item.filename)
                                                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                                .foregroundStyle(isSelected ? Theme.textPrimary : Theme.textSecondary)
                                                .lineLimit(1)
                                            HStack(spacing: 3) {
                                                if item.additions > 0 {
                                                    Text("+\(item.additions)")
                                                        .foregroundStyle(Theme.diffAdded)
                                                }
                                                if item.deletions > 0 {
                                                    Text("−\(item.deletions)")
                                                        .foregroundStyle(Theme.diffRemoved)
                                                }
                                            }
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        }
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 6)
                                        .background(
                                            isSelected
                                                ? Theme.accent.opacity(0.14)
                                                : Theme.surfaceRaised.opacity(0.6)
                                        )
                                        .overlay(
                                            Capsule()
                                                .stroke(
                                                    isSelected ? Theme.accent.opacity(0.55) : Theme.hairline,
                                                    lineWidth: 1
                                                )
                                        )
                                        .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }
                        .background(Theme.surface)

                        Rectangle().fill(Theme.hairline).frame(height: 1)
                    }

                    HStack(spacing: 10) {
                        Text(activeDiff.file_path)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                        Spacer()
                        HStack(spacing: 6) {
                            if activeDiff.additions > 0 || activeDiff.deletions == 0 {
                                Text("+\(activeDiff.additions)")
                                    .foregroundStyle(Theme.diffAdded)
                            }
                            if activeDiff.deletions > 0 {
                                Text("−\(activeDiff.deletions)")
                                    .foregroundStyle(Theme.diffRemoved)
                            }
                        }
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Theme.surface)

                    Rectangle().fill(Theme.border).frame(height: 1)

                    RemoteCodeDiffChunkedCanvas(patch: activeDiff.patch)
                        .equatable()
                }
            }
            .navigationTitle(activeDiff.filename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    RemoteCodeDiffToolbarActions(
                        diffID: activeDiff.id,
                        filePath: activeDiff.file_path,
                        patch: activeDiff.patch,
                        resolvedFilePath: resolvedFilePath,
                        onOpenFile: { path in
                            dismiss()
                            onOpenFile(path)
                        },
                        onSendFeedback: onSendFeedback.map { send in
                            { snippet in
                                dismiss()
                                send(snippet)
                            }
                        }
                    )
                }
            }
        }
    }
}

/// Chunked native-TextKit diff canvas for `RemoteCodeDiffSheet` so 1,000+ line
/// patches render lazily in 80-line native `UITextView` slabs with uniform width.
private struct RemoteCodeDiffChunkedCanvas: View, Equatable {
    let patch: String

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.patch == rhs.patch
    }

    var body: some View {
        let split = UnifiedDiffAttributedBuilder.chunks(for: patch, linesPerChunk: 80)
        let sharedMinWidth = ceil(
            CGFloat(split.maxColumns) * UnifiedDiffAttributedBuilder.estimatedCharAdvance()
        ) + UnifiedDiffAttributedBuilder.horizontalInset * 2 + 8

        ScrollView([.vertical, .horizontal]) {
            if split.chunks.count <= 1 {
                UnifiedDiffCodeView(
                    patch: patch,
                    minContentWidth: sharedMinWidth
                )
                .equatable()
                .padding(12)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(split.chunks.enumerated()), id: \.offset) { _, chunk in
                        UnifiedDiffCodeView(
                            patch: chunk,
                            minContentWidth: sharedMinWidth
                        )
                        .equatable()
                    }
                }
                .padding(12)
            }
        }
    }
}

/// Isolates transient copy checkmark and comment-alert draft state from the
/// heavy diff canvas so toolbar interactions never re-evaluate the patch view.
private struct RemoteCodeDiffToolbarActions: View {
    let diffID: String
    let filePath: String
    let patch: String
    let resolvedFilePath: String?
    let onOpenFile: (String) -> Void
    let onSendFeedback: ((String) -> Void)?

    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var showingCommentAlert = false
    @State private var commentDraft = ""

    var body: some View {
        HStack(spacing: 12) {
            if onSendFeedback != nil {
                Button {
                    commentDraft = ""
                    showingCommentAlert = true
                } label: {
                    Image(systemName: "text.bubble")
                }
                .accessibilityLabel(Text("Comment on diff"))
            }

            Button {
                UIPasteboard.general.string = patch
                MobileHaptics.success()
                copied = true
                copyResetTask?.cancel()
                copyResetTask = Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    guard !Task.isCancelled else { return }
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
            }
            .accessibilityLabel(Text("Copy diff"))

            if let path = resolvedFilePath {
                Button {
                    onOpenFile(path)
                } label: {
                    Label("Preview", systemImage: "eye")
                }
            }
        }
        .onChange(of: diffID) { _, _ in
            copied = false
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .alert(String(localized: "Comment on file"), isPresented: $showingCommentAlert) {
            TextField(String(localized: "Add feedback for the Agent…"), text: $commentDraft)
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Insert")) {
                let trimmed = commentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, let onSendFeedback else { return }
                let snippet = "`\(filePath)`: \(trimmed)"
                onSendFeedback(snippet)
            }
        } message: {
            Text(filePath)
        }
    }
}

struct AgentTokenUsagePill: View {
    let usage: RemoteAgentTokenUsage

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "chart.bar.fill")
                .font(.system(size: 9))
            Text(TokenCountFormatter.abbreviate(usage.total_tokens))
        }
        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(Theme.surface)
        .overlay(Capsule().stroke(Theme.hairline, lineWidth: 1))
        .clipShape(Capsule())
    }
}

/// Inline task execution steps card rendered directly inside its owning turn
/// in the scrollable thread timeline so it scrolls naturally with the task.
struct RemoteAgentChecklistCard: View {
    let entryIdentity: String
    let checklist: RemoteAgentSessionChecklist
    var isSessionRunning: Bool = true

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var userExpandedOverride: Bool?

    private var isExpanded: Bool {
        userExpandedOverride ?? (checklist.hasIncompleteSteps || checklist.hasFailedSteps || checklist.steps.count <= 6)
    }

    private var isChecklistAnimating: Bool {
        guard isSessionRunning, !reduceMotion else { return false }
        return !checklist.inProgressSteps.isEmpty
            || (checklist.hasIncompleteSteps && !checklist.hasFailedSteps)
    }

    private var accentColor: Color {
        if checklist.hasFailedSteps { return .orange }
        if checklist.allFinished { return .green }
        if !checklist.inProgressSteps.isEmpty { return Theme.accent }
        return Theme.textSecondary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    userExpandedOverride = !isExpanded
                }
            } label: {
                HStack(spacing: 7) {
                    Image(
                        systemName: checklist.allFinished
                            ? "checkmark.circle.fill"
                            : (checklist.hasFailedSteps ? "exclamationmark.circle.fill" : "checklist")
                    )
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accentColor)

                    Text(
                        String(
                            format: String(localized: "%lld/%lld steps"),
                            Int64(checklist.completedCount),
                            Int64(checklist.totalCount)
                        )
                    )
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(accentColor)
                    .contentTransition(.numericText())
                    .animation(.easeOut(duration: 0.2), value: checklist.completedCount)

                    if let summary = checklist.headerSummary, !summary.isEmpty {
                        Text("·")
                            .foregroundStyle(Theme.textTertiary)
                        RemoteChecklistShimmerText(
                            text: summary,
                            isAnimating: isChecklistAnimating
                        )
                    }

                    Spacer(minLength: 6)

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Theme.border)
                            .frame(width: 36, height: 4)
                        if checklist.progressFraction > 0 {
                            Capsule()
                                .fill(accentColor)
                                .frame(
                                    width: max(3, 36 * CGFloat(max(0, min(1, checklist.progressFraction)))),
                                    height: 4
                                )
                                .animation(.easeOut(duration: 0.24), value: checklist.progressFraction)
                        }
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(.easeOut(duration: 0.16), value: isExpanded)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(checklist.steps.enumerated()), id: \.offset) { _, step in
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            stepIcon(for: step.status)
                                .frame(width: 13)
                            Text(step.title)
                                .font(.caption.weight(step.status == "in_progress" ? .semibold : .regular))
                                .foregroundStyle(stepColor(for: step.status))
                                .strikethrough(step.status == "skipped")
                                .lineLimit(2)
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 9)
            }
        }
        .background(Theme.surface)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.border, lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onChange(of: entryIdentity) { _, _ in
            userExpandedOverride = nil
        }
    }

    @ViewBuilder
    private func stepIcon(for status: String) -> some View {
        switch status {
        case "completed":
            Image(systemName: "checkmark")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(.green)
        case "in_progress":
            RemoteChecklistPulseDot(
                isAnimating: isChecklistAnimating,
                isDark: colorScheme == .dark
            )
        case "failed":
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 10))
                .foregroundStyle(.orange)
        case "skipped":
            Image(systemName: "minus.circle")
                .font(.system(size: 9.5))
                .foregroundStyle(Theme.textTertiary)
        default:
            Image(systemName: "circle")
                .font(.system(size: 8.5))
                .foregroundStyle(Theme.textTertiary)
        }
    }

    private func stepColor(for status: String) -> Color {
        switch status {
        case "in_progress": return Theme.accentForeground
        case "completed", "skipped": return Theme.textTertiary
        case "failed": return .orange
        default: return Theme.textPrimary
        }
    }
}

/// GPU render-server pulse dot replacing per-step 30 Hz SwiftUI `TimelineView`s
/// with zero main-thread body invalidations per frame.
private struct RemoteChecklistPulseDot: View {
    let isAnimating: Bool
    let isDark: Bool

    @State private var expanded = false

    var body: some View {
        ZStack {
            if isAnimating {
                Circle()
                    .fill(Theme.accent.opacity(isDark ? 0.48 : 0.38))
                    .frame(width: 6.5, height: 6.5)
                    .scaleEffect(expanded ? 2.0 : 1.0)
                    .opacity(expanded ? 0.0 : 1.0)
                    .animation(
                        .easeOut(duration: 1.5).repeatForever(autoreverses: false),
                        value: expanded
                    )
                    .onAppear {
                        expanded = true
                    }
                    .onDisappear {
                        expanded = false
                    }
            }
            Circle()
                .fill(Theme.accent.opacity(isDark ? 0.16 : 0.12))
                .frame(width: 10, height: 10)
            Circle()
                .fill(Theme.accentForeground)
                .frame(width: 6.5, height: 6.5)
        }
        .frame(width: 13, height: 13)
    }
}

/// Render-server opacity pulse replacing the 60 Hz `GeometryReader` + `TimelineView`
/// + offscreen `.mask` shimmer (0% SwiftUI CPU work while active).
private struct RemoteChecklistShimmerText: View {
    let text: String
    let isAnimating: Bool

    @State private var dimPhase = false

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(isAnimating ? Theme.accentForeground : Theme.textSecondary)
            .opacity(isAnimating ? (dimPhase ? 0.55 : 1.0) : 1.0)
            .lineLimit(1)
            .truncationMode(.tail)
            .animation(
                isAnimating
                    ? .easeInOut(duration: 1.05).repeatForever(autoreverses: true)
                    : .default,
                value: dimPhase
            )
            .onAppear {
                if isAnimating {
                    dimPhase = true
                }
            }
            .onChange(of: isAnimating) { _, active in
                dimPhase = active
            }
            .onDisappear {
                dimPhase = false
            }
    }
}

/// Geometry snapshot used by `ChatScrollPinningState` to distinguish user-driven scrolling
/// from layout/keyboard viewport resizes, content growth, and top-edge pagination.
struct ChatScrollMetrics: Equatable, Sendable {
    let visibleMinY: CGFloat
    let visibleMaxY: CGFloat
    let contentHeight: CGFloat
    let containerHeight: CGFloat

    init(
        visibleMinY: CGFloat = 0,
        visibleMaxY: CGFloat,
        contentHeight: CGFloat,
        containerHeight: CGFloat
    ) {
        self.visibleMinY = visibleMinY
        self.visibleMaxY = visibleMaxY
        self.contentHeight = contentHeight
        self.containerHeight = containerHeight
    }

    init(geometry: ScrollGeometry) {
        self.visibleMinY = geometry.visibleRect.minY
        self.visibleMaxY = geometry.visibleRect.maxY
        self.contentHeight = geometry.contentSize.height
        self.containerHeight = geometry.visibleRect.height > 0
            ? geometry.visibleRect.height
            : geometry.containerSize.height
    }

    /// True when the entire content fits inside the viewport or the visible bottom edge
    /// is within `threshold` points of the bottom of the content.
    func isNearBottom(threshold: CGFloat = 80) -> Bool {
        guard contentHeight > containerHeight + 1 else { return true }
        return visibleMaxY >= contentHeight - threshold
    }

    /// True when the scrollable content exceeds the viewport and the visible top edge
    /// is within `threshold` points of the top of the transcript.
    func isNearTop(threshold: CGFloat = 180) -> Bool {
        guard contentHeight > containerHeight + 1 else { return false }
        return visibleMinY <= threshold
    }
}

/// Pure state machine governing bottom-pinned chat transcripts across keyboard show/hide,
/// status banner toggles, async history prepends, and user scrolling.
struct ChatScrollPinningState: Equatable, Sendable {
    private(set) var isPinnedToBottom: Bool = true
    private(set) var isUserScrolling: Bool = false
    private(set) var lastMetrics: ChatScrollMetrics?
    private(set) var awaitingPrependAdjustment: Bool = false

    enum Action: Equatable, Sendable {
        case none
        case scrollToBottom(animated: Bool)
        case adjustTopOffset(CGFloat)
    }

    mutating func handleScrollPhaseChange(from oldPhase: ScrollPhase, to newPhase: ScrollPhase) {
        let wasUserScrolling = isUserScrolling
        switch newPhase {
        case .tracking, .interacting, .decelerating:
            isUserScrolling = true
        case .idle, .animating:
            isUserScrolling = false
            if wasUserScrolling, let metrics = lastMetrics {
                isPinnedToBottom = metrics.isNearBottom()
            }
        }
    }

    /// Arms scroll-offset preservation right before prepending older history above
    /// the current reading viewport so newly inserted turns do not jump the user
    /// away from the line they were reading.
    mutating func beginPrependAnchor() {
        awaitingPrependAdjustment = true
        isPinnedToBottom = false
    }

    /// Releases a pending prepend anchor when loading fails or yields no new turns.
    mutating func cancelPrependAnchor() {
        awaitingPrependAdjustment = false
    }

    /// True when scrolling near the top edge (or pulling past top on a short page)
    /// should automatically load the next earlier page of transcript history.
    func shouldAutoLoadEarlier(
        hasEarlierContent: Bool,
        isLoadingEarlier: Bool,
        threshold: CGFloat = 180
    ) -> Bool {
        guard hasEarlierContent, !isLoadingEarlier, !awaitingPrependAdjustment else {
            return false
        }
        guard let metrics = lastMetrics else { return false }
        if metrics.contentHeight > metrics.containerHeight + 1 {
            if !isPinnedToBottom && metrics.isNearTop(threshold: threshold) {
                return true
            }
            return isUserScrolling && metrics.visibleMinY <= -12
        }
        // Short loaded window that fits on screen: load earlier turns when the user pulls down.
        return isUserScrolling && metrics.visibleMinY <= -12
    }

    mutating func handleGeometryChange(to newMetrics: ChatScrollMetrics) -> Action {
        let previous = lastMetrics
        lastMetrics = newMetrics

        if awaitingPrependAdjustment,
           let previous,
           newMetrics.contentHeight > previous.contentHeight + 1.0 {
            let delta = newMetrics.contentHeight - previous.contentHeight
            awaitingPrependAdjustment = false
            isPinnedToBottom = false
            return .adjustTopOffset(max(0, previous.visibleMinY + delta))
        }

        if newMetrics.contentHeight <= newMetrics.containerHeight + 1 {
            isPinnedToBottom = true
            return .none
        }

        if isUserScrolling {
            isPinnedToBottom = newMetrics.isNearBottom()
            return .none
        }

        // Ignore non-user layout resizes (keyboard open/close, banner changes) when deciding
        // whether to detach from the bottom; instead re-pin if we were already following bottom.
        guard isPinnedToBottom else { return .none }

        let containerChanged = previous.map { abs($0.containerHeight - newMetrics.containerHeight) > 0.5 } ?? false
        let contentGrew = previous.map { newMetrics.contentHeight > $0.contentHeight + 0.5 } ?? false
        if (containerChanged || contentGrew) && !newMetrics.isNearBottom(threshold: 12) {
            return .scrollToBottom(animated: false)
        }
        return .none
    }

    mutating func pinToBottom(animated: Bool) -> Action {
        awaitingPrependAdjustment = false
        isPinnedToBottom = true
        isUserScrolling = false
        return .scrollToBottom(animated: animated)
    }
}

/// Non-observable reference box for `ChatScrollPinningState` so 120Hz scroll
/// geometry updates never invalidate `PinnedBottomScrollView.body` on every frame.
@MainActor
private final class PinnedBottomScrollController {
    var state = ChatScrollPinningState()
}

/// Bottom-pinned chat transcript container that keeps high-frequency scroll
/// geometry state outside SwiftUI `@State` (invalidating only when the jump
/// button flips visibility), while automatically loading earlier history pages
/// near the top edge and preserving reading position when older entries prepend.
struct PinnedBottomScrollView<Content: View, JumpButton: View>: View {
    let scrollFingerprint: String
    let scrollToBottomTrigger: UInt64
    let bottomID: String
    let contentPadding: EdgeInsets
    var hasEarlierContent: Bool = false
    var isLoadingEarlier: Bool = false
    var cancelPrependAnchorToken: UInt64 = 0
    var onLoadEarlier: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content
    @ViewBuilder let jumpButton: (@escaping () -> Void) -> JumpButton

    @State private var controller = PinnedBottomScrollController()
    @State private var showJumpButton = false
    @State private var scrollPosition = ScrollPosition(idType: String.self)

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        content()
                        Color.clear
                            .frame(height: 8)
                            .id(bottomID)
                    }
                    .padding(contentPadding)
                }
                .scrollPosition($scrollPosition)
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.top, for: .alignment)
                .scrollDismissesKeyboard(.interactively)
                .onScrollPhaseChange { oldPhase, newPhase in
                    controller.state.handleScrollPhaseChange(from: oldPhase, to: newPhase)
                    syncJumpButtonVisibility()
                    maybeTriggerAutoLoadEarlier()
                }
                .onScrollGeometryChange(for: ChatScrollMetrics.self) { geo in
                    ChatScrollMetrics(geometry: geo)
                } action: { _, newMetrics in
                    let action = controller.state.handleGeometryChange(to: newMetrics)
                    syncJumpButtonVisibility()
                    performScrollAction(action, using: proxy)
                    maybeTriggerAutoLoadEarlier()
                }
                .onChange(of: isLoadingEarlier) { wasLoading, nowLoading in
                    if !wasLoading && nowLoading {
                        controller.state.beginPrependAnchor()
                        syncJumpButtonVisibility()
                    }
                }
                .onChange(of: cancelPrependAnchorToken) { _, _ in
                    controller.state.cancelPrependAnchor()
                }
                .task(id: scrollFingerprint) {
                    guard controller.state.isPinnedToBottom else { return }
                    await Task.yield()
                    guard controller.state.isPinnedToBottom else { return }
                    proxy.scrollTo(bottomID, anchor: .bottom)
                }
                .onChange(of: scrollToBottomTrigger) { _, _ in
                    let action = controller.state.pinToBottom(animated: true)
                    syncJumpButtonVisibility()
                    performScrollAction(action, using: proxy)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                    repinIfNeededAfterKeyboardTransition(using: proxy)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                    repinIfNeededAfterKeyboardTransition(using: proxy)
                }

                if showJumpButton {
                    jumpButton {
                        let action = controller.state.pinToBottom(animated: true)
                        syncJumpButtonVisibility()
                        performScrollAction(action, using: proxy)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }
            }
        }
    }

    private func syncJumpButtonVisibility() {
        let shouldShow = !controller.state.isPinnedToBottom
        if showJumpButton != shouldShow {
            showJumpButton = shouldShow
        }
    }

    private func maybeTriggerAutoLoadEarlier() {
        guard let onLoadEarlier,
              controller.state.shouldAutoLoadEarlier(
                  hasEarlierContent: hasEarlierContent,
                  isLoadingEarlier: isLoadingEarlier
              ) else {
            return
        }
        controller.state.beginPrependAnchor()
        syncJumpButtonVisibility()
        onLoadEarlier()
    }

    private func repinIfNeededAfterKeyboardTransition(using proxy: ScrollViewProxy) {
        guard controller.state.isPinnedToBottom, !controller.state.isUserScrolling else { return }
        if let metrics = controller.state.lastMetrics, metrics.isNearBottom(threshold: 12) {
            return
        }
        proxy.scrollTo(bottomID, anchor: .bottom)
    }

    private func performScrollAction(_ action: ChatScrollPinningState.Action, using proxy: ScrollViewProxy) {
        switch action {
        case .none:
            return
        case .scrollToBottom(let animated):
            if animated {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(bottomID, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
        case .adjustTopOffset(let targetY):
            scrollPosition.scrollTo(y: targetY)
        }
    }
}
