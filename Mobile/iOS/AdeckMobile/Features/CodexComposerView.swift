import PhotosUI
import SwiftUI
import UIKit

/// Floating Codex-style 24pt rounded composer pill supporting both active thread
/// follow-ups (multi-image attachments, camera capture, clipboard paste, inline
/// `@` / `/` / `$` autocomplete, skills, slash commands, quick commands, prompt
/// history, voice dictation, stop + steer + follow-up queue, offline queueing)
/// and new-thread launches (inline configuration chips).
struct CodexComposerView<LeadingChips: View>: View {
    @Binding var text: String
    let placeholder: String
    @Binding var isFocused: Bool
    let isEffectivelyOffline: Bool
    let isSending: Bool
    let isAgentRunning: Bool
    let isStopping: Bool
    let canSend: Bool
    let supportsAttachments: Bool
    let isLoadingAttachment: Bool
    var isEditable: Bool = true
    var selectedSkill: RemoteAgentSkill?
    var attachments: [CodexMobileComposerAttachment] = []
    var transferSummary: CodexComposerTransferSummary? = nil
    var completionHeader: String = ""
    var completionItems: [CodexMobileCompletionItem] = []
    var supportsBotMentions: Bool = false
    var recentPrompts: [String] = []
    let isDictationListening: Bool
    var sendAccessibilityLabel: LocalizedStringKey? = nil
    var caretUTF16: Binding<Int>? = nil
    var requestedCaretUTF16: Binding<Int?>? = nil
    var onRemoveSkill: (() -> Void)? = nil
    var onOpenSkills: (() -> Void)? = nil
    var onOpenSlashCommands: (() -> Void)? = nil
    var onOpenQuickCommands: (() -> Void)? = nil
    var onOpenPhotoPicker: (() -> Void)? = nil
    var onOpenFilePicker: (() -> Void)? = nil
    var onOpenCamera: (() -> Void)? = nil
    var onPasteImage: ((UIImage) -> Void)? = nil
    var onInsertTrigger: ((String) -> Void)? = nil
    var onSelectRecentPrompt: ((String) -> Void)? = nil
    var onSelectCompletion: ((CodexMobileCompletionItem) -> Void)? = nil
    var onDismissCompletion: (() -> Void)? = nil
    var onPreviewAttachment: ((CodexMobileComposerAttachment) -> Void)? = nil
    var onAnnotateAttachment: ((CodexMobileComposerAttachment) -> Void)? = nil
    var onRetryAttachment: ((UUID) -> Void)? = nil
    var onRetryFailedAttachments: (() -> Void)? = nil
    var onCancelUploads: (() -> Void)? = nil
    var onRemoveAttachment: ((UUID) -> Void)? = nil
    var onHistoryUp: (() -> Bool)? = nil
    var onHistoryDown: (() -> Bool)? = nil
    var onToggleDictation: (() -> Void)? = nil
    var onSend: () -> Void
    var onSteerNow: (() -> Void)? = nil
    var onStop: (() -> Void)? = nil
    @ViewBuilder var leadingChips: () -> LeadingChips

    @State private var inputHeight: CGFloat = 34
    @State private var localCaret: Int = 0
    @State private var localRequestedCaret: Int?

    private var effectiveCaret: Binding<Int> {
        caretUTF16 ?? $localCaret
    }

    private var effectiveRequestedCaret: Binding<Int?> {
        requestedCaretUTF16 ?? $localRequestedCaret
    }

    private var hasPlusMenuItems: Bool {
        onOpenPhotoPicker != nil
            || onOpenFilePicker != nil
            || onOpenCamera != nil
            || onOpenSkills != nil
            || onOpenSlashCommands != nil
            || onOpenQuickCommands != nil
            || onInsertTrigger != nil
    }

    private var hasInFlightUploads: Bool {
        isLoadingAttachment || attachments.contains(where: { $0.transferState.isInFlight })
    }

    private var hasFailedUploads: Bool {
        attachments.contains(where: { $0.transferState.isFailed })
    }

    private var canAddMoreAttachments: Bool {
        supportsAttachments && attachments.count < CodexComposerAttachmentLimits.maxCount && !isEffectivelyOffline && !isSending
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !completionItems.isEmpty, let onSelectCompletion {
                inlineCompletionTray(onSelect: onSelectCompletion)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            VStack(alignment: .leading, spacing: 8) {
                if let selectedSkill {
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.sparkles")
                        Text("/\(selectedSkill.name.trimmingCharacters(in: CharacterSet(charactersIn: "/")))")
                            .lineLimit(1)
                        if let onRemoveSkill {
                            Button(action: onRemoveSkill) {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("Remove selected skill"))
                        }
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Theme.surfaceRaised)
                    .clipShape(Capsule())
                }

                if let transferSummary, transferSummary.isVisible {
                    attachmentTransferStatusBar(transferSummary)
                }

                if !attachments.isEmpty {
                    attachmentStrip
                }

                CodexGrowingTextView(
                    text: $text,
                    measuredHeight: $inputHeight,
                    caretUTF16: effectiveCaret,
                    requestedCaretUTF16: effectiveRequestedCaret,
                    isFocused: $isFocused,
                    placeholder: placeholder,
                    isEditable: isEditable,
                    isCompletionActive: !completionItems.isEmpty,
                    onSubmit: { forceImmediate in
                        if !completionItems.isEmpty, let first = completionItems.first, let onSelectCompletion {
                            onSelectCompletion(first)
                        } else if forceImmediate, isAgentRunning, let onSteerNow, canSend, !isSending, !hasInFlightUploads, !hasFailedUploads {
                            onSteerNow()
                        } else if canSend, !isSending, !hasInFlightUploads, !hasFailedUploads {
                            onSend()
                        }
                    },
                    onCompletionAccept: {
                        if let first = completionItems.first, let onSelectCompletion {
                            onSelectCompletion(first)
                        }
                    },
                    onCompletionDismiss: {
                        onDismissCompletion?()
                    },
                    onHistoryUp: {
                        onHistoryUp?() ?? false
                    },
                    onHistoryDown: {
                        onHistoryDown?() ?? false
                    },
                    onPasteImage: { image in
                        if canAddMoreAttachments {
                            onPasteImage?(image)
                        }
                    }
                )
                .frame(height: inputHeight)
                .padding(.horizontal, 2)
                .padding(.top, 2)

                HStack(spacing: 7) {
                    if hasPlusMenuItems {
                        plusMenuButton
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            leadingChips()
                        }
                        .padding(.trailing, 12)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .mask(
                        HStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(
                                colors: [.black, .clear],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: 14)
                        }
                    )

                    if let onToggleDictation {
                        Button(action: onToggleDictation) {
                            Image(systemName: isDictationListening ? "mic.fill" : "mic")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(isDictationListening ? Theme.danger : Theme.textSecondary)
                                .frame(width: 32, height: 32)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Voice dictation"))
                    }

                    actionButtonCluster
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 9)
            .background(Theme.composerSurface)
            .overlay(
                RoundedRectangle(cornerRadius: Theme.composerRadius, style: .continuous)
                    .stroke(
                        isFocused ? Theme.accent.opacity(0.45) : Theme.composerBorder,
                        lineWidth: 1
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: Theme.composerRadius, style: .continuous))
            .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
        }
    }

    // MARK: - Inline Autocomplete Tray (@ / $)

    private func inlineCompletionTray(
        onSelect: @escaping (CodexMobileCompletionItem) -> Void
    ) -> some View {
        let hasBots = completionItems.contains(where: \.isBot)
        let hasFiles = completionItems.contains(where: \.isFile)
        let showGroupLabels = hasBots && hasFiles
        let firstFileIndex = completionItems.firstIndex(where: \.isFile)

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(completionHeader)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
                if let onDismissCompletion {
                    Button(action: onDismissCompletion) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Dismiss suggestions"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 7)
            .padding(.bottom, 4)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(completionItems.enumerated()), id: \.element.id) { idx, item in
                        if showGroupLabels && idx == 0 && item.isBot {
                            Text(String(localized: "Bots"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Theme.textTertiary)
                                .padding(.horizontal, 10)
                                .padding(.top, 3)
                                .padding(.bottom, 1)
                        } else if showGroupLabels && idx == firstFileIndex {
                            Rectangle()
                                .fill(Theme.hairline)
                                .frame(height: 1)
                                .padding(.horizontal, 10)
                                .padding(.top, 4)
                                .padding(.bottom, 2)
                            Text(String(localized: "Workspace Files"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Theme.textTertiary)
                                .padding(.horizontal, 10)
                                .padding(.top, 2)
                                .padding(.bottom, 1)
                        }

                        Button {
                            onSelect(item)
                        } label: {
                            HStack(spacing: 8) {
                                completionLeadingIcon(for: item)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.title)
                                        .font(.system(
                                            size: 13,
                                            weight: item.isBot ? .semibold : .medium,
                                            design: .monospaced
                                        ))
                                        .foregroundStyle(Theme.textPrimary)
                                        .lineLimit(1)
                                    if let subtitle = item.subtitle, !subtitle.isEmpty {
                                        Text(subtitle)
                                            .font(.system(size: 11))
                                            .foregroundStyle(Theme.textSecondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 6)
            }
            .frame(maxHeight: 216)
        }
        .background(Theme.composerSurface)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.composerBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.10), radius: 10, y: 3)
    }

    @ViewBuilder
    private func completionLeadingIcon(for item: CodexMobileCompletionItem) -> some View {
        if case .bot(let botID, let handle) = item.kind {
            let tint = BotVisualStyle.accentColor(for: botID)
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [tint, tint.opacity(0.78)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 20, height: 20)
                .overlay {
                    if let symbol = BotVisualStyle.symbolName(for: botID) {
                        Image(systemName: symbol)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                    } else {
                        let initial = String(handle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1))
                            .uppercased()
                        Text(initial.isEmpty ? "B" : initial)
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                )
                .accessibilityHidden(true)
        } else {
            Image(systemName: item.iconName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(item.isFile ? Theme.textSecondary : Theme.accent)
                .frame(width: 20)
        }
    }

    // MARK: - Multi-Media Attachment Transfer Status & Strip

    private func attachmentTransferStatusBar(_ summary: CodexComposerTransferSummary) -> some View {
        HStack(spacing: 7) {
            if summary.activeCount > 0 {
                ProgressView()
                    .controlSize(.mini)
                    .tint(Theme.accent)
                Group {
                    if summary.totalBytes > 0 {
                        Text(
                            String(
                                format: String(localized: "Uploading %lld%% · %@ / %@"),
                                Int64(summary.percentInt),
                                CodexComposerAttachmentLimits.formatByteCount(summary.bytesSent),
                                CodexComposerAttachmentLimits.formatByteCount(summary.totalBytes)
                            )
                        )
                        .monospacedDigit()
                    } else {
                        Text(String(localized: "Preparing attachment…"))
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)

                if !summary.transport.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text(summary.transport == "p2p" ? "E2EE · P2P" : "E2EE · Relay")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    }
                    .foregroundStyle(Theme.accentForeground)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Theme.accent.opacity(0.14), in: Capsule())
                }

                Spacer(minLength: 4)

                if let onCancelUploads {
                    Button(action: onCancelUploads) {
                        Text(String(localized: "Cancel"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                }
            } else if summary.failedCount > 0 {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.danger)
                Text(
                    summary.failedCount == 1
                        ? String(localized: "1 attachment failed to upload")
                        : String(format: String(localized: "%lld attachments failed to upload"), Int64(summary.failedCount))
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.danger)
                .lineLimit(1)

                Spacer(minLength: 4)

                if let onRetryFailedAttachments {
                    Button(action: onRetryFailedAttachments) {
                        Text(String(localized: "Retry"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.accentForeground)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Theme.surfaceRaised.opacity(0.75), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { item in
                    ZStack(alignment: .topTrailing) {
                        if item.isFile || (item.previewImage == nil && !item.isImage) {
                            fileAttachmentCard(item)
                        } else {
                            mediaAttachmentTile(item)
                        }

                        if let onRemoveAttachment {
                            Button {
                                onRemoveAttachment(item.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 16))
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, Color.black.opacity(0.72))
                            }
                            .buttonStyle(.plain)
                            .offset(x: 4, y: -4)
                            .accessibilityLabel(Text("Remove attachment"))
                        }
                    }
                    .padding(.top, 4)
                    .padding(.trailing, 4)
                }

                if canAddMoreAttachments, (onOpenPhotoPicker != nil || onOpenFilePicker != nil) {
                    addMoreAttachmentTile
                        .padding(.top, 4)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    @ViewBuilder
    private func mediaAttachmentTile(_ item: CodexMobileComposerAttachment) -> some View {
        ZStack(alignment: .bottomLeading) {
            Button {
                if item.transferState.isFailed {
                    onRetryAttachment?(item.id)
                } else if item.transferState.isReady {
                    if let onPreviewAttachment {
                        onPreviewAttachment(item)
                    } else if item.isImage {
                        onAnnotateAttachment?(item)
                    }
                }
            } label: {
                ZStack {
                    if let preview = item.previewImage {
                        Image(uiImage: preview)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Rectangle()
                            .fill(Theme.surfaceRaised)
                            .overlay {
                                Image(systemName: item.isVideo ? "film.fill" : "photo.fill")
                                    .font(.system(size: 20))
                                    .foregroundStyle(Theme.textTertiary)
                            }
                    }

                    // Live transfer overlay for uploading / failed states.
                    switch item.transferState {
                    case .preparing:
                        Color.black.opacity(0.45)
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    case .uploading(let sent, let total, _):
                        let fraction = total > 0 ? min(1.0, Double(sent) / Double(total)) : 0
                        Color.black.opacity(0.52)
                        ZStack {
                            Circle()
                                .stroke(Color.white.opacity(0.28), lineWidth: 2.5)
                            Circle()
                                .trim(from: 0, to: fraction)
                                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                            Text("\(Int((fraction * 100).rounded()))%")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white)
                        }
                        .frame(width: 34, height: 34)
                    case .failed:
                        Color.black.opacity(0.62)
                        VStack(spacing: 2) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                            Text(String(localized: "Retry"))
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    case .ready:
                        EmptyView()
                    }
                }
                .frame(width: 58, height: 58)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(
                            item.transferState.isFailed
                                ? Theme.danger
                                : (item.isAnnotated ? Theme.attention : Theme.border),
                            lineWidth: (item.isAnnotated || item.transferState.isFailed) ? 1.5 : 1
                        )
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(item.isVideo ? "Attached video" : "Preview image"))
            .contextMenu {
                if item.transferState.isFailed, let onRetryAttachment {
                    Button {
                        onRetryAttachment(item.id)
                    } label: {
                        Label("Retry upload", systemImage: "arrow.clockwise")
                    }
                }
                if item.isImage && item.transferState.isReady {
                    if let onPreviewAttachment {
                        Button {
                            onPreviewAttachment(item)
                        } label: {
                            Label("Preview image", systemImage: "eye")
                        }
                    }
                    if let onAnnotateAttachment, !item.attachment.isUploadedPath {
                        Button {
                            onAnnotateAttachment(item)
                        } label: {
                            Label("Annotate Pins", systemImage: "mappin.and.ellipse")
                        }
                    }
                }
                if let onRemoveAttachment {
                    Button(role: .destructive) {
                        onRemoveAttachment(item.id)
                    } label: {
                        Label("Remove attachment", systemImage: "trash")
                    }
                }
            }

            if item.isVideo && item.transferState.isReady {
                HStack(spacing: 2) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 7.5, weight: .bold))
                    if let dur = item.videoDurationSeconds {
                        Text(CodexComposerAttachmentLimits.formatDuration(dur))
                            .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.68), in: Capsule())
                .padding(3.5)
            } else if item.isImage && !item.attachment.isUploadedPath, let onAnnotateAttachment {
                Button {
                    onAnnotateAttachment(item)
                } label: {
                    Image(systemName: "mappin.and.ellipse")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(4)
                        .background(
                            (item.isAnnotated ? Theme.attention : Color.black.opacity(0.62)),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .padding(4)
                .accessibilityLabel(Text("Annotate Pins"))
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if item.attachment.isUploadedPath && item.transferState.isReady {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Theme.success)
                    .padding(3)
            }
        }
    }

    private func fileAttachmentCard(_ item: CodexMobileComposerAttachment) -> some View {
        let kind = item.fileKind
        return Button {
            if item.transferState.isFailed {
                onRetryAttachment?(item.id)
            } else if item.transferState.isReady {
                onPreviewAttachment?(item)
            }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(
                                (item.transferState.isFailed ? Theme.danger : kind.accentColor)
                                    .opacity(0.15)
                            )
                        Image(systemName: item.transferState.isFailed ? "arrow.clockwise" : kind.symbolName)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(item.transferState.isFailed ? Theme.danger : kind.accentColor)
                    }
                    .frame(width: 32, height: 32)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.filename)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        fileTransferSubtitle(item)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 9)
                .frame(maxHeight: .infinity)

                if case .uploading(let sent, let total, _) = item.transferState {
                    let fraction = total > 0 ? min(1.0, Double(sent) / Double(total)) : 0
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Theme.border.opacity(0.5))
                            Rectangle()
                                .fill(Theme.accent)
                                .frame(width: geo.size.width * fraction)
                        }
                    }
                    .frame(height: 2.5)
                }
            }
            .frame(width: 164, height: 58)
            .background(Theme.surfaceRaised.opacity(0.92))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(
                        item.transferState.isFailed ? Theme.danger : Theme.border,
                        lineWidth: item.transferState.isFailed ? 1.5 : 1
                    )
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            if item.transferState.isFailed, let onRetryAttachment {
                Button {
                    onRetryAttachment(item.id)
                } label: {
                    Label("Retry upload", systemImage: "arrow.clockwise")
                }
            }
            if let onRemoveAttachment {
                Button(role: .destructive) {
                    onRemoveAttachment(item.id)
                } label: {
                    Label("Remove attachment", systemImage: "trash")
                }
            }
        }
    }

    @ViewBuilder
    private func fileTransferSubtitle(_ item: CodexMobileComposerAttachment) -> some View {
        switch item.transferState {
        case .preparing:
            Text(String(localized: "Preparing…"))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
        case .uploading(let sent, let total, _):
            let pct = total > 0 ? Int((Double(sent) / Double(total) * 100.0).rounded()) : 0
            Text("\(pct)% · \(CodexComposerAttachmentLimits.formatByteCount(sent))/\(CodexComposerAttachmentLimits.formatByteCount(total))")
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.accentForeground)
                .lineLimit(1)
        case .ready:
            HStack(spacing: 4) {
                Text(CodexComposerAttachmentLimits.formatByteCount(item.fileSizeBytes))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                if item.attachment.isUploadedPath {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Theme.success)
                }
            }
            .lineLimit(1)
        case .failed(let message):
            Text(message)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.danger)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var addMoreAttachmentTile: some View {
        let tileLabel = VStack(spacing: 3) {
            Image(systemName: "plus")
                .font(.system(size: 14, weight: .semibold))
            Text("\(attachments.count)/\(CodexComposerAttachmentLimits.maxCount)")
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
        }
        .foregroundStyle(Theme.textSecondary)
        .frame(width: 52, height: 58)
        .background(Theme.surfaceRaised.opacity(0.8))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Theme.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

        if let onOpenPhotoPicker, let onOpenFilePicker {
            Menu {
                Button(action: onOpenPhotoPicker) {
                    Label("Photos & Videos", systemImage: "photo.on.rectangle.angled")
                }
                Button(action: onOpenFilePicker) {
                    Label("Choose Files", systemImage: "doc.badge.plus")
                }
            } label: {
                tileLabel
            }
            .accessibilityLabel(Text("Add attachment"))
        } else if let onOpenPhotoPicker {
            Button(action: onOpenPhotoPicker) {
                tileLabel
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Attach Photo"))
        } else if let onOpenFilePicker {
            Button(action: onOpenFilePicker) {
                tileLabel
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Choose Files"))
        }
    }

    // MARK: - Plus Menu & Action Cluster

    private var plusMenuButton: some View {
        Menu {
            if supportsAttachments, let onOpenPhotoPicker {
                Button(action: onOpenPhotoPicker) {
                    Label("Photos & Videos", systemImage: "photo.on.rectangle.angled")
                }
                .disabled(!canAddMoreAttachments)
            }
            if supportsAttachments, let onOpenFilePicker {
                Button(action: onOpenFilePicker) {
                    Label("Choose Files", systemImage: "doc.badge.plus")
                }
                .disabled(!canAddMoreAttachments)
            }
            if supportsAttachments,
               UIImagePickerController.isSourceTypeAvailable(.camera),
               let onOpenCamera {
                Button(action: onOpenCamera) {
                    Label("Take Photo", systemImage: "camera")
                }
                .disabled(!canAddMoreAttachments)
            }
            if supportsAttachments,
               UIPasteboard.general.hasImages,
               let onPasteImage {
                Button {
                    if let img = UIPasteboard.general.image {
                        onPasteImage(img)
                    }
                } label: {
                    Label("Paste Image", systemImage: "doc.on.clipboard")
                }
                .disabled(!canAddMoreAttachments)
            }

            if onInsertTrigger != nil || onOpenSlashCommands != nil || onOpenSkills != nil {
                Divider()
            }

            if let onInsertTrigger {
                Button {
                    onInsertTrigger("@")
                } label: {
                    Label(
                        supportsBotMentions
                            ? String(localized: "Mention Bot or File (@)")
                            : String(localized: "Mention File (@)"),
                        systemImage: "at"
                    )
                }
                .disabled(isEffectivelyOffline)
            }
            if let onOpenSlashCommands {
                Button(action: onOpenSlashCommands) {
                    Label("Slash Commands", systemImage: "command")
                }
            }
            if let onOpenSkills {
                Button(action: onOpenSkills) {
                    Label("Skills", systemImage: "wand.and.sparkles")
                }
                .disabled(isEffectivelyOffline)
            }
            if let onOpenQuickCommands {
                Button(action: onOpenQuickCommands) {
                    Label("Quick Commands", systemImage: "bolt.horizontal")
                }
            }

            if !recentPrompts.isEmpty, let onSelectRecentPrompt {
                Divider()
                Menu {
                    ForEach(Array(recentPrompts.suffix(6).reversed().enumerated()), id: \.offset) { _, prompt in
                        Button {
                            onSelectRecentPrompt(prompt)
                        } label: {
                            Text(prompt)
                                .lineLimit(1)
                        }
                    }
                } label: {
                    Label("Recent Prompts", systemImage: "clock.arrow.circlepath")
                }
            }
        } label: {
            Group {
                if isLoadingAttachment {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(Theme.textSecondary)
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .frame(width: 30, height: 30)
            .background(Theme.surfaceRaised)
            .clipShape(Circle())
        }
        .accessibilityLabel(Text("Add attachment or command"))
    }

    @ViewBuilder
    private var actionButtonCluster: some View {
        let sendReady = canSend && !isSending && !hasInFlightUploads && !hasFailedUploads

        HStack(spacing: 6) {
            // Keep Stop ALWAYS accessible while the Agent is actively running.
            if isAgentRunning && !isEffectivelyOffline, let onStop {
                Button(action: onStop) {
                    Group {
                        if isStopping {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 32, height: 32)
                    .background(Theme.danger.opacity(isStopping ? 0.6 : 0.92))
                    .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(isStopping)
                .accessibilityLabel(Text("Stop"))
            }

            if isAgentRunning && !isEffectivelyOffline && sendReady, let onSteerNow {
                Button(action: onSteerNow) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: 32, height: 32)
                        .background(Theme.surfaceRaised)
                        .overlay(Circle().stroke(Theme.border, lineWidth: 1))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Steer now"))
            }

            if !isAgentRunning || sendReady || isEffectivelyOffline || hasInFlightUploads {
                Button {
                    guard sendReady else { return }
                    onSend()
                } label: {
                    Group {
                        if isSending {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(Theme.primaryActionForeground)
                        } else if hasInFlightUploads {
                            let progress = transferSummary?.fractionCompleted ?? 0
                            ZStack {
                                Circle()
                                    .stroke(Theme.border, lineWidth: 2)
                                Circle()
                                    .trim(from: 0, to: max(0.08, progress))
                                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .frame(width: 24, height: 24)
                        } else {
                            Image(
                                systemName: (isEffectivelyOffline || isAgentRunning)
                                    ? "clock.arrow.circlepath"
                                    : "arrow.up"
                            )
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundStyle(
                                sendReady
                                    ? (isEffectivelyOffline ? Color.white : Theme.primaryActionForeground)
                                    : Theme.textTertiary
                            )
                        }
                    }
                    .frame(width: 34, height: 34)
                    .background(
                        sendReady
                            ? (isEffectivelyOffline ? Theme.warning : Theme.primaryActionFill)
                            : Theme.surfaceRaised
                    )
                    .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!sendReady)
                .accessibilityLabel(
                    hasInFlightUploads
                        ? Text("Uploading attachments")
                        : (sendAccessibilityLabel.map { Text($0) }
                            ?? (isEffectivelyOffline
                                ? Text("Queue message")
                                : (isAgentRunning ? Text("Queue follow-up") : Text("Send"))))
                )
            }
        }
    }
}

/// Compact pill chip used inside the Codex composer footer (model, effort, mode, agent, workspace).
struct CodexComposerChipLabel: View {
    let icon: String
    let text: String
    var showChevron: Bool = false
    var tint: Color? = nil

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .medium))
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
            if showChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
            }
        }
        .foregroundStyle(tint ?? Theme.textSecondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background((tint?.opacity(0.14)) ?? Theme.surfaceRaised.opacity(0.85))
        .clipShape(Capsule())
    }
}
