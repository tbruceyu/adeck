import AppKit
import Foundation

/// Builds a unified `WincConversationDocument` from `AgentConversationTurn`s and
/// produces context-aware native macOS menus for every conversation element.
@MainActor
enum AgentSessionConversationBuilder {
    static let collapsedSubagentsLimit = 6

    static func buildDocument(
        turns: [AgentConversationTurn],
        hiddenTurnCount: Int,
        isLoadingEarlierTurns: Bool,
        isSessionRunning: Bool,
        isSessionWaitingAttention: Bool,
        workingDirectory: String?,
        palette: CodexThreadPalette,
        expansionState: AgentPreviewExpansionState,
        copiedPromptTurnID: String?,
        materializedImageURLs: [String: URL],
        runningStatusText: String? = nil,
        waitingAttentionDetail: String? = nil,
        hasLiveComposer: Bool = true,
        turnSubagentRuns: [String: [AgentTurnSubagentRun]] = [:],
        turnChecklists: [String: AgentSessionChecklist] = [:],
        steerableTurnIDs: Set<String> = [],
        steerButtonLabel: String = "",
        streamReveal: AgentResponseStreamRevealController? = nil
    ) -> WincConversationDocument {
        var items: [WincConversationItem] = []
        items.reserveCapacity(turns.count * 3 + 2)

        if hiddenTurnCount > 0 {
            let label = String(
                format: String(localized: "Show %lld earlier turns"),
                Int64(hiddenTurnCount)
            )
            items.append(WincConversationItem(
                id: "__load_earlier__",
                turnID: "",
                spacingTop: 0,
                payload: .loadEarlierBanner(label: label, loading: isLoadingEarlierTurns)
            ))
        }

        let lastTurnID = turns.last?.id

        for (turnIdx, turn) in turns.enumerated() {
            let isFirstInDoc = items.isEmpty
            var isFirstInTurn = true
            func nextSpacing() -> Float {
                defer { isFirstInTurn = false }
                if isFirstInDoc && isFirstInTurn { return 0 }
                return isFirstInTurn ? 28 : 14
            }

            let isLatestTurn = (turn.id == lastTurnID)
            let isTurnRunning = isLatestTurn && isSessionRunning
            let isTurnWaitingAttention = isLatestTurn && isSessionWaitingAttention

            // 1. User prompt bubble
            if let prompt = turn.prompt {
                let extractedFiles = AgentComposerPromptFileExtractor.extract(from: prompt.text)
                let resolvedOrdinals = Set(prompt.imageAttachments.compactMap { att in
                    let key = imageKey(turnID: turn.id, attachmentID: att.id)
                    return materializedImageURLs[key] == nil ? nil : att.ordinal
                })
                let presentationText = AgentPromptImagePresentation.displayText(
                    extractedFiles.cleanedText,
                    resolvedOrdinals: resolvedOrdinals,
                    attachments: prompt.imageAttachments,
                    imageLabel: { ordinal in
                        String(format: String(localized: "Image %lld"), Int64(ordinal))
                    }
                )
                let isPromptExpanded = expansionState.expandedPromptTurnIDs.contains(turn.id)
                let isLong = AgentTranscriptDisplay.needsExpansion(
                    presentationText,
                    characterCount: presentationText.count,
                    previewLimit: CodexThreadTurnView.promptPreviewLimit,
                    lineLimit: CodexThreadTurnView.promptLineLimit
                )
                let displayText = AgentTranscriptDisplay.preview(
                    presentationText,
                    limit: isPromptExpanded
                        ? AgentTranscriptDisplay.expandedLimit
                        : CodexThreadTurnView.promptPreviewLimit,
                    lineLimit: isPromptExpanded ? nil : CodexThreadTurnView.promptLineLimit
                )
                let expandLabel = isLong
                    ? (isPromptExpanded
                        ? String(localized: "Show Less")
                        : String(localized: "Show More"))
                    : ""
                let timestamp = turn.startedAt.map { AgentRelativeTime.string(from: $0) } ?? ""
                let attachments: [WincConversationAttachment] = prompt.imageAttachments.compactMap { att in
                    let key = imageKey(turnID: turn.id, attachmentID: att.id)
                    guard let url = materializedImageURLs[key] else { return nil }
                    let label = att.isVideo
                        ? String(format: String(localized: "Open video %lld"), Int64(att.ordinal))
                        : String(format: String(localized: "Open image %lld"), Int64(att.ordinal))
                    return WincConversationAttachment(
                        id: att.id,
                        ordinal: UInt32(max(0, att.ordinal)),
                        path: url.path(percentEncoded: false),
                        label: label
                    )
                }
                let fileAttachments: [WincConversationFileAttachment] = extractedFiles.files.map { file in
                    let resolvedPath = file.resolvedURL(workingDirectory: workingDirectory)?
                        .path(percentEncoded: false) ?? file.rawPath
                    return WincConversationFileAttachment(
                        id: file.id,
                        path: resolvedPath,
                        name: file.displayName,
                        subtitle: file.subtitle,
                        isDirectory: file.isDirectory
                    )
                }

                let steerLabel = steerableTurnIDs.contains(turn.id) ? steerButtonLabel : ""

                items.append(WincConversationItem(
                    id: "\(turn.id):prompt",
                    turnID: turn.id,
                    spacingTop: nextSpacing(),
                    payload: .userBubble(
                        text: displayText,
                        copyText: prompt.text,
                        timestamp: timestamp,
                        expandLabel: expandLabel,
                        copied: copiedPromptTurnID == turn.id,
                        attachments: attachments,
                        fileAttachments: fileAttachments,
                        steerLabel: steerLabel
                    )
                ))
            }

            // 2. Interleaved assistant Markdown blocks & collapsible tool-activity groups
            let timelineBlocks = CodexTurnTimelineBuilder.build(
                turn: turn,
                isTurnRunning: isTurnRunning
            )
            let hasRunningToolGroup = timelineBlocks.contains { block in
                if case .toolGroup(_, _, _, _, let running) = block { return running }
                return false
            }

            for block in timelineBlocks {
                switch block {
                case .assistantMessage(let blockID, let message, _, let isLast):
                    let isExpanded = expansionState.isMessageExpanded(
                        turnID: turn.id,
                        blockID: blockID,
                        isLast: isLast
                    )
                    let isLong = AgentTranscriptDisplay.needsExpansion(
                        message.text,
                        characterCount: message.characterCount,
                        previewLimit: CodexThreadTurnView.responsePreviewLimit,
                        lineLimit: CodexThreadTurnView.responseLineLimit
                    )
                    let displayText: String = if !isLong || isExpanded {
                        message.text
                    } else {
                        AgentTranscriptDisplay.preview(
                            message.text,
                            limit: CodexThreadTurnView.responsePreviewLimit,
                            lineLimit: CodexThreadTurnView.responseLineLimit
                        )
                    }
                    let reveal = streamReveal?.displayMarkdown(
                        for: blockID,
                        fullDisplayText: displayText
                    ) ?? (markdown: displayText, isRevealing: false)
                    // Skip caching throwaway partial reveal slices in the file-linker LRU;
                    // full linkification runs automatically the frame reveal completes.
                    let renderedMarkdown: String = if reveal.isRevealing {
                        reveal.markdown
                    } else {
                        AgentMarkdownFileLinker.cachedLinkify(
                            displayText,
                            workingDirectory: workingDirectory
                        ) ?? displayText
                    }
                    let expandLabel = (!reveal.isRevealing && isLong)
                        ? (isExpanded
                            ? String(localized: "Show Less")
                            : String(localized: "Show More"))
                        : ""
                    let footerMeta: String = if !reveal.isRevealing, isLast, let duration = turn.duration, duration >= 0.1 {
                        CodexDurationFormatter.format(duration)
                    } else {
                        ""
                    }

                    items.append(WincConversationItem(
                        id: blockID,
                        turnID: turn.id,
                        spacingTop: nextSpacing(),
                        payload: .assistantMarkdown(
                            markdown: renderedMarkdown,
                            copyMarkdown: message.text,
                            fontScale: 1.0,
                            expandLabel: expandLabel,
                            footerMeta: footerMeta
                        )
                    ))

                case .toolGroup(let groupID, _, let tools, let duration, let groupRunning):
                    let isExpanded = expansionState.isToolGroupExpanded(
                        turnID: turn.id,
                        groupID: groupID
                    )
                    let summary = CodexInlineToolGroupSection.summaryLine(
                        tools: tools,
                        duration: duration,
                        isRunning: groupRunning
                    )

                    let steps: [WincConversationToolStep] = isExpanded
                        ? tools.map { tool in
                            let info = CodexToolSummaryExtractor.summary(for: tool)
                            let previewURL = CodexToolSummaryExtractor.fileURL(
                                for: tool,
                                workingDirectory: workingDirectory
                            )
                            let stepExpanded = expansionState.expandedToolIDs.contains(tool.id)
                            let cat: WincConversationToolStep.Category = switch info.category {
                            case .thinking: .thinking
                            case .command: .command
                            case .read: .read
                            case .search: .search
                            case .edit: .edit
                            case .subagent: .other
                            case .plan: .other
                            case .other: .other
                            }
                            let st: WincConversationToolStep.Status = switch tool.status {
                            case .completed: .completed
                            case .running: .running
                            case .failed: .failed
                            }
                            let inputText = stepExpanded
                                ? AgentTranscriptDisplay.preview(
                                    tool.input,
                                    limit: AgentTranscriptDisplay.codePreviewLimit,
                                    lineLimit: 80
                                )
                                : ""
                            let outputText: String
                            if stepExpanded {
                                if let output = tool.output, !output.isEmpty {
                                    outputText = AgentTranscriptDisplay.preview(
                                        output,
                                        limit: AgentTranscriptDisplay.codePreviewLimit,
                                        lineLimit: 80
                                    )
                                } else if tool.hasOutput {
                                    outputText = String(localized: "Loading")
                                } else {
                                    outputText = ""
                                }
                            } else {
                                outputText = ""
                            }
                            return WincConversationToolStep(
                                id: tool.id,
                                category: cat,
                                status: st,
                                title: info.title,
                                subtitle: info.subtitle ?? "",
                                previewPath: previewURL?.path(percentEncoded: false) ?? "",
                                isExpanded: stepExpanded,
                                inputLabel: tool.isThinking
                                    ? String(localized: "Thought")
                                    : String(localized: "Input"),
                                inputText: inputText,
                                outputLabel: String(localized: "Output"),
                                outputText: outputText,
                                emptyOutputLabel: tool.isThinking
                                    ? ""
                                    : String(localized: "Tool output unavailable")
                            )
                        }
                        : []

                    items.append(WincConversationItem(
                        id: groupID,
                        turnID: turn.id,
                        spacingTop: nextSpacing(),
                        payload: .toolGroup(
                            summary: summary,
                            isRunning: groupRunning,
                            isExpanded: isExpanded,
                            steps: steps
                        )
                    ))
                }
            }

            // 3. Running / waiting / empty status row
            let pendingQuestions = isLatestTurn
                ? AgentQuestionToolParser.pendingQuestions(
                    in: turn,
                    isTurnWaitingAttention: isTurnWaitingAttention
                )
                : []

            // In standalone / read-only views (without the interactive live
            // composer prompt card), render unanswered questions inline so
            // waiting-for-input never hides the actual question content.
            if !hasLiveComposer, !pendingQuestions.isEmpty, turn.responses.isEmpty {
                let markdown = AgentQuestionToolParser.markdownSummary(for: pendingQuestions)
                items.append(WincConversationItem(
                    id: "\(turn.id):pending-questions",
                    turnID: turn.id,
                    spacingTop: nextSpacing(),
                    payload: .assistantMarkdown(
                        markdown: markdown,
                        copyMarkdown: markdown,
                        fontScale: 1.0,
                        expandLabel: "",
                        footerMeta: ""
                    )
                ))
            }

            if isTurnRunning && !hasRunningToolGroup {
                let customStatus = runningStatusText?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let label = (customStatus?.isEmpty == false)
                    ? customStatus!
                    : String(localized: "Working...")
                items.append(WincConversationItem(
                    id: "\(turn.id):status-running",
                    turnID: turn.id,
                    spacingTop: nextSpacing(),
                    payload: .statusRow(kind: 0, text: label)
                ))
            } else if isTurnWaitingAttention && (turn.responses.isEmpty || !pendingQuestions.isEmpty) {
                let trimmedHookDetail = waitingAttentionDetail?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = AgentQuestionToolParser.inlineSummary(for: pendingQuestions)
                    ?? ((trimmedHookDetail?.isEmpty == false) ? trimmedHookDetail : nil)
                let label = detail.map {
                    String(format: String(localized: "Waiting for input · %@"), $0)
                } ?? String(localized: "Waiting for input")
                items.append(WincConversationItem(
                    id: "\(turn.id):status-waiting",
                    turnID: turn.id,
                    spacingTop: nextSpacing(),
                    payload: .statusRow(kind: 1, text: label)
                ))
            } else if !isTurnRunning && timelineBlocks.isEmpty && turn.diffs.isEmpty {
                items.append(WincConversationItem(
                    id: "\(turn.id):status-empty",
                    turnID: turn.id,
                    spacingTop: nextSpacing(),
                    payload: .statusRow(kind: 2, text: String(localized: "No final response recorded"))
                ))
            }

            // 4. Subagents executed in this turn (quick-jump & aggregated change stats)
            if let allRuns = turnSubagentRuns[turn.id], !allRuns.isEmpty {
                let showAll = expansionState.expandedSubagentsCardTurnIDs.contains(turn.id)
                let visibleRuns = (showAll || allRuns.count <= Self.collapsedSubagentsLimit)
                    ? allRuns
                    : Array(allRuns.prefix(Self.collapsedSubagentsLimit))
                let runningCount = allRuns.count(where: { $0.status == .running })
                let totalFiles = allRuns.reduce(0) { $0 + $1.diffSummary.fileCount }
                let totalAdditions = allRuns.reduce(0) { $0 + $1.diffSummary.additions }
                let totalDeletions = allRuns.reduce(0) { $0 + $1.diffSummary.deletions }
                let hasDiffStats = totalFiles > 0 || totalAdditions > 0 || totalDeletions > 0

                let title = allRuns.count == 1
                    ? String(localized: "1 subagent")
                    : String(format: String(localized: "%lld subagents"), Int64(allRuns.count))
                let runningLabel = runningCount > 0
                    ? String(format: String(localized: "%lld running"), Int64(runningCount))
                    : ""
                let filesSummary: String = if totalFiles == 1 {
                    String(localized: "1 file")
                } else if totalFiles > 1 {
                    String(format: String(localized: "%lld files"), Int64(totalFiles))
                } else {
                    ""
                }
                let footerToggle: String = if allRuns.count > Self.collapsedSubagentsLimit {
                    showAll
                        ? String(localized: "Show Less")
                        : String(
                            format: String(localized: "Show %lld more subagents"),
                            Int64(allRuns.count - Self.collapsedSubagentsLimit)
                        )
                } else {
                    ""
                }
                let wireRuns: [WincConversationSubagentRun] = visibleRuns.map { run in
                    let st: WincConversationSubagentRun.Status = switch run.status {
                    case .completed: .completed
                    case .running: .running
                    case .stopped: .stopped
                    case .failed: .failed
                    }
                    let displayName = run.invocationCount > 1
                        ? "\(run.displayName) ×\(run.invocationCount)"
                        : run.displayName
                    let filesLabel: String = if run.diffSummary.fileCount == 1 {
                        String(localized: "1 file")
                    } else if run.diffSummary.fileCount > 1 {
                        String(format: String(localized: "%lld files"), Int64(run.diffSummary.fileCount))
                    } else {
                        ""
                    }
                    return WincConversationSubagentRun(
                        subagentID: run.subagentID,
                        status: st,
                        displayName: displayName,
                        description: run.description,
                        duration: run.durationText ?? "",
                        fileCount: UInt32(max(0, run.diffSummary.fileCount)),
                        filesLabel: filesLabel,
                        additions: UInt32(max(0, run.diffSummary.additions)),
                        deletions: UInt32(max(0, run.diffSummary.deletions)),
                        canOpen: run.canOpen
                    )
                }

                items.append(WincConversationItem(
                    id: "\(turn.id):subagents",
                    turnID: turn.id,
                    spacingTop: nextSpacing(),
                    payload: .subagentsCard(
                        title: title,
                        runningLabel: runningLabel,
                        filesSummary: filesSummary,
                        additions: UInt32(max(0, totalAdditions)),
                        deletions: UInt32(max(0, totalDeletions)),
                        hasDiffStats: hasDiffStats,
                        viewDiffLabel: hasDiffStats ? String(localized: "View diff") : "",
                        footerToggleLabel: footerToggle,
                        runs: wireRuns
                    )
                ))
            }

            // 5. Merged changed files card
            if !turn.mergedDiffs.isEmpty {
                let allDiffs = turn.mergedDiffs
                let showAll = expansionState.expandedDiffCardTurnIDs.contains(turn.id)
                let visibleDiffs = (showAll || allDiffs.count <= CodexChangedFilesCard.collapsedFileLimit)
                    ? allDiffs
                    : Array(allDiffs.prefix(CodexChangedFilesCard.collapsedFileLimit))
                let stats = allDiffs.reduce((additions: 0, deletions: 0)) {
                    ($0.additions + $1.additions, $0.deletions + $1.deletions)
                }
                let title = allDiffs.count == 1
                    ? String(localized: "1 file changed")
                    : String(format: String(localized: "%lld files changed"), Int64(allDiffs.count))
                let footerToggle: String = if allDiffs.count > CodexChangedFilesCard.collapsedFileLimit {
                    showAll
                        ? String(localized: "Show Less")
                        : String(
                            format: String(localized: "Show %lld more files"),
                            Int64(allDiffs.count - CodexChangedFilesCard.collapsedFileLimit)
                        )
                } else {
                    ""
                }
                let files: [WincConversationChangedFile] = visibleDiffs.map { diff in
                    let fileName = (diff.filePath as NSString).lastPathComponent
                    let dir = (diff.filePath as NSString).deletingLastPathComponent
                    let parentDir = (dir.isEmpty || dir == ".") ? "" : dir
                    let previewURL = AgentMarkdownFileLinker.resolveExistingFileURL(
                        diff.filePath,
                        workingDirectory: workingDirectory
                    )
                    let badge = WincConversationChangedFile.badge(
                        for: fileName,
                        isDark: palette.isDark
                    )
                    return WincConversationChangedFile(
                        diffID: diff.id,
                        fileName: fileName,
                        parentDir: parentDir,
                        fullPath: diff.filePath,
                        previewPath: previewURL?.path(percentEncoded: false) ?? "",
                        extBadge: badge.label,
                        badgeRGB: badge.rgb,
                        isDeleted: diff.isDeleted,
                        deletedLabel: String(localized: "Deleted"),
                        additions: UInt32(max(0, diff.additions)),
                        deletions: UInt32(max(0, diff.deletions))
                    )
                }

                items.append(WincConversationItem(
                    id: "\(turn.id):diffs",
                    turnID: turn.id,
                    spacingTop: nextSpacing(),
                    payload: .changedFilesCard(
                        title: title,
                        additions: UInt32(max(0, stats.additions)),
                        deletions: UInt32(max(0, stats.deletions)),
                        viewDiffLabel: String(localized: "View diff"),
                        footerToggleLabel: footerToggle,
                        files: files
                    )
                ))
            }

            // 6. Per-turn inline task checklist card (permanently preserved on its owning turn)
            if let checklist = turnChecklists[turn.id], !checklist.steps.isEmpty {
                let countLabel = String(
                    format: String(localized: "%lld/%lld steps"),
                    Int64(checklist.completedCount),
                    Int64(checklist.totalCount)
                )
                let tone: UInt8 = if checklist.hasFailedSteps {
                    3
                } else if checklist.allFinished {
                    2
                } else if !checklist.inProgressSteps.isEmpty {
                    1
                } else {
                    0
                }
                let isExpanded = expansionState.isChecklistExpanded(
                    turnID: turn.id,
                    checklist: checklist
                )
                let wireSteps: [WincConversationChecklistStep] = checklist.steps.map { step in
                    let st: WincConversationChecklistStep.Status = switch step.status {
                    case .pending: .pending
                    case .inProgress: .inProgress
                    case .completed: .completed
                    case .failed: .failed
                    case .skipped: .skipped
                    }
                    return WincConversationChecklistStep(title: step.title, status: st)
                }
                items.append(WincConversationItem(
                    id: "\(turn.id):checklist",
                    turnID: turn.id,
                    spacingTop: nextSpacing(),
                    payload: .checklistCard(
                        countLabel: countLabel,
                        summary: checklist.headerStatusSummary ?? "",
                        explanation: checklist.explanation ?? "",
                        progress: Float(checklist.progressFraction),
                        tone: tone,
                        isRunning: isTurnRunning && checklist.hasIncompleteSteps,
                        isExpanded: isExpanded,
                        steps: wireSteps
                    )
                ))
            }

            _ = turnIdx
        }

        return WincConversationDocument(
            baseDirectory: workingDirectory,
            maxColumnWidth: Float(AgentConversationLayout.maxColumnWidth),
            padX: Float(AgentConversationLayout.horizontalPadding),
            padTop: 22,
            padBottom: 36,
            customBgRGB: palette.canvasBgRGB,
            items: items
        )
    }

    static func imageKey(turnID: String, attachmentID: String) -> String {
        "\(turnID)::\(attachmentID)"
    }

    /// Maps canonical per-turn checklists from `AdeckDaemon` onto their owning
    /// `AgentConversationTurn.id` so every turn keeps its checklist permanently
    /// inline without pinning to the bottom or vanishing on subsequent turns.
    static func resolveTurnChecklists(
        turns: [AgentConversationTurn],
        checklists: [AgentSessionChecklist],
        fallbackChecklist: AgentSessionChecklist?
    ) -> [String: AgentSessionChecklist] {
        guard !turns.isEmpty else { return [:] }
        let sourceList: [AgentSessionChecklist] = if !checklists.isEmpty {
            checklists
        } else if let fallbackChecklist {
            [fallbackChecklist]
        } else {
            []
        }
        guard !sourceList.isEmpty else { return [:] }

        var byTurnID: [String: String] = [:]
        byTurnID.reserveCapacity(turns.count * 2)
        for turn in turns {
            byTurnID[turn.id] = turn.id
            if let explicit = turn.turnID, !explicit.isEmpty {
                byTurnID[explicit] = turn.id
            }
        }

        var resolved: [String: AgentSessionChecklist] = [:]
        for checklist in sourceList where !checklist.steps.isEmpty {
            if let explicit = checklist.turnID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty {
                if let matched = byTurnID[explicit] {
                    resolved[matched] = checklist
                    continue
                }
                if let updatedAt = checklist.updatedAt,
                   let tsMatched = turns.last(where: { ($0.startedAt ?? .distantFuture) <= updatedAt.addingTimeInterval(0.5) }) {
                    resolved[tsMatched.id] = checklist
                }
                continue
            }
            if let updatedAt = checklist.updatedAt,
               let tsMatched = turns.last(where: { ($0.startedAt ?? .distantFuture) <= updatedAt.addingTimeInterval(0.5) }) {
                resolved[tsMatched.id] = checklist
            } else if let last = turns.last {
                resolved[last.id] = checklist
            }
        }
        return resolved
    }

    // MARK: - Context-Aware Native macOS Menu

    static func buildContextMenu(
        target: WincConversationContextTarget,
        selectedText: String?,
        turns: [AgentConversationTurn],
        expansionState: AgentPreviewExpansionState,
        workingDirectory: String?,
        turnSubagentRuns: [String: [AgentTurnSubagentRun]] = [:],
        turnChecklists: [String: AgentSessionChecklist] = [:],
        steerableTurnIDs: Set<String> = [],
        onSelectAll: @escaping () -> Void,
        onAction: @escaping (WincConversationAction) -> Void,
        onCopyLazyToolOutput: ((String) -> Void)? = nil,
        onAskInSideChat: ((String) -> Void)? = nil
    ) -> NSMenu {
        let menu = NSMenu()

        func addItem(_ title: String, systemImage: String? = nil, enabled: Bool = true, action: @escaping () -> Void) {
            let item = ClosureMenuItem(title: title, action: action)
            item.isEnabled = enabled
            if let systemImage, let img = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil) {
                item.image = img
            }
            menu.addItem(item)
        }

        if let selectedText, !selectedText.isEmpty {
            addItem(String(localized: "Copy"), systemImage: "doc.on.doc") {
                AgentSessionClipboard.copy(selectedText)
            }
            if let onAskInSideChat {
                addItem(
                    String(localized: "Ask in Side Chat"),
                    systemImage: "bubble.left.and.text.bubble.right"
                ) {
                    onAskInSideChat(selectedText)
                }
            }
            menu.addItem(.separator())
        }

        let turnByID: [String: AgentConversationTurn] = Dictionary(
            uniqueKeysWithValues: turns.map { ($0.id, $0) }
        )

        switch target {
        case .link(let url):
            let isWeb = url.hasPrefix("http://") || url.hasPrefix("https://") || url.hasPrefix("mailto:")
            addItem(
                isWeb ? String(localized: "Open Link") : String(localized: "Preview File"),
                systemImage: isWeb ? "safari" : "doc.text.magnifyingglass"
            ) {
                if isWeb {
                    onAction(.openURL(url: url))
                } else {
                    onAction(.openFile(path: url))
                }
            }
            addItem(String(localized: "Copy Link"), systemImage: "link") {
                AgentSessionClipboard.copy(url)
            }

        case .codeBlock(let turnID, let blockID, let code):
            if !code.isEmpty {
                addItem(String(localized: "Copy Code Block"), systemImage: "doc.on.doc") {
                    AgentSessionClipboard.copy(code)
                }
                if let onAskInSideChat, (selectedText ?? "").isEmpty {
                    addItem(
                        String(localized: "Ask in Side Chat"),
                        systemImage: "bubble.left.and.text.bubble.right"
                    ) {
                        onAskInSideChat(code)
                    }
                }
            }
            if let md = findAssistantMarkdown(turn: turnByID[turnID], blockID: blockID) {
                addItem(String(localized: "Copy Markdown"), systemImage: "doc.plaintext") {
                    AgentSessionClipboard.copy(md)
                }
            }

        case .prompt(let turnID):
            if steerableTurnIDs.contains(turnID) {
                addItem(String(localized: "Steer immediately (⌥M)"), systemImage: "bolt.fill") {
                    onAction(.steerPrompt(turnID: turnID))
                }
                menu.addItem(.separator())
            }
            if let prompt = turnByID[turnID]?.prompt {
                let imageCount = prompt.imageAttachments.count { !$0.isVideo }
                let cleanText = AdeckImageClipboard.cleanedPromptText(prompt.text)
                if imageCount > 0 {
                    if !cleanText.isEmpty {
                        addItem(String(localized: "Copy Prompt & Images"), systemImage: "doc.on.doc") {
                            onAction(.copyPrompt(turnID: turnID))
                        }
                        addItem(String(localized: "Copy Prompt Text Only"), systemImage: "doc.plaintext") {
                            onAction(.copyPromptTextOnly(turnID: turnID))
                        }
                    } else {
                        addItem(
                            imageCount > 1
                                ? String(localized: "Copy Images")
                                : String(localized: "Copy Image"),
                            systemImage: "doc.on.doc"
                        ) {
                            onAction(.copyPrompt(turnID: turnID))
                        }
                    }
                } else if !prompt.text.isEmpty {
                    addItem(String(localized: "Copy Prompt"), systemImage: "doc.on.doc") {
                        onAction(.copyPrompt(turnID: turnID))
                    }
                }
            }

        case .image(let turnID, let attachmentID):
            let prompt = turnByID[turnID]?.prompt
            let attachment = prompt?.imageAttachments.first(where: { $0.id == attachmentID })
            if attachment?.isVideo == true {
                addItem(String(localized: "Play Video"), systemImage: "play.circle") {
                    onAction(.openImage(turnID: turnID, attachmentID: attachmentID))
                }
            } else {
                addItem(String(localized: "Open Image"), systemImage: "eye") {
                    onAction(.openImage(turnID: turnID, attachmentID: attachmentID))
                }
                addItem(String(localized: "Copy Image"), systemImage: "doc.on.doc") {
                    onAction(.copyImage(turnID: turnID, attachmentID: attachmentID))
                }
                addItem(String(localized: "Annotate Image…"), systemImage: "mappin.and.ellipse") {
                    onAction(.annotateImage(turnID: turnID, attachmentID: attachmentID))
                }
            }
            if let prompt,
               prompt.imageAttachments.contains(where: { !$0.isVideo }),
               !AdeckImageClipboard.cleanedPromptText(prompt.text).isEmpty {
                addItem(String(localized: "Copy Prompt & Images"), systemImage: "square.on.square") {
                    onAction(.copyPrompt(turnID: turnID))
                }
            }
            if let fileURL = attachment?.fileURL {
                menu.addItem(.separator())
                addItem(String(localized: "Reveal in Finder"), systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                }
                addItem(String(localized: "Copy Path"), systemImage: "link") {
                    AgentSessionClipboard.copy(fileURL.path(percentEncoded: false))
                }
            }

        case .fileAttachment(let turnID, let attachmentID):
            if let prompt = turnByID[turnID]?.prompt,
               let file = AgentComposerPromptFileExtractor.extract(from: prompt.text).files.first(where: { $0.id == attachmentID }) {
                let resolvedURL = file.resolvedURL(workingDirectory: workingDirectory)
                let copyPath = resolvedURL?.path(percentEncoded: false) ?? file.rawPath
                addItem(String(localized: "Preview File"), systemImage: "doc.text.magnifyingglass") {
                    onAction(.openFile(path: copyPath))
                }
                if let resolvedURL,
                   FileManager.default.fileExists(atPath: resolvedURL.path(percentEncoded: false)) {
                    addItem(String(localized: "Reveal in Finder"), systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([resolvedURL])
                    }
                }
                menu.addItem(.separator())
                addItem(String(localized: "Copy Path"), systemImage: "link") {
                    AgentSessionClipboard.copy(copyPath)
                }
                addItem(String(localized: "Copy File Name"), systemImage: "doc.on.doc") {
                    AgentSessionClipboard.copy(file.displayName)
                }
                if !prompt.text.isEmpty {
                    menu.addItem(.separator())
                    addItem(String(localized: "Copy Prompt"), systemImage: "doc.plaintext") {
                        onAction(.copyPrompt(turnID: turnID))
                    }
                }
            }

        case .assistant(let turnID, let blockID):
            if let md = findAssistantMarkdown(turn: turnByID[turnID], blockID: blockID) {
                addItem(String(localized: "Copy Markdown"), systemImage: "doc.plaintext") {
                    AgentSessionClipboard.copy(md)
                }
                if let onAskInSideChat, (selectedText ?? "").isEmpty {
                    addItem(
                        String(localized: "Ask in Side Chat"),
                        systemImage: "bubble.left.and.text.bubble.right"
                    ) {
                        onAskInSideChat(md)
                    }
                }
            }

        case .toolGroup(let turnID, let groupID):
            let isExpanded = expansionState.isToolGroupExpanded(turnID: turnID, groupID: groupID)
            addItem(
                isExpanded ? String(localized: "Collapse") : String(localized: "Expand"),
                systemImage: isExpanded ? "chevron.up" : "chevron.down"
            ) {
                onAction(.toggleToolGroup(turnID: turnID, groupID: groupID))
            }

        case .toolStep(let turnID, let toolID):
            let isExpanded = expansionState.expandedToolIDs.contains(toolID)
            addItem(
                isExpanded ? String(localized: "Collapse") : String(localized: "Expand"),
                systemImage: isExpanded ? "chevron.up" : "chevron.down"
            ) {
                onAction(.toggleToolStep(turnID: turnID, toolID: toolID))
            }
            if let tool = turnByID[turnID]?.tools.first(where: { $0.id == toolID }) {
                if let previewURL = CodexToolSummaryExtractor.fileURL(
                    for: tool,
                    workingDirectory: workingDirectory
                ) {
                    menu.addItem(.separator())
                    addItem(String(localized: "Preview File"), systemImage: "doc.text.magnifyingglass") {
                        AgentMarkdownHostActions.presentFilePreview(previewURL)
                    }
                    addItem(String(localized: "Reveal in Finder"), systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([previewURL])
                    }
                    addItem(String(localized: "Copy Path"), systemImage: "doc.on.doc") {
                        AgentSessionClipboard.copy(previewURL.path(percentEncoded: false))
                    }
                }
                if !tool.input.isEmpty || !(tool.output?.isEmpty ?? true) || tool.hasOutput {
                    menu.addItem(.separator())
                }
                if !tool.input.isEmpty {
                    addItem(String(localized: "Copy Input"), systemImage: "doc.on.doc") {
                        AgentSessionClipboard.copy(tool.input)
                    }
                }
                if let output = tool.output, !output.isEmpty {
                    addItem(String(localized: "Copy Output"), systemImage: "doc.plaintext") {
                        AgentSessionClipboard.copy(output)
                    }
                } else if tool.hasOutput, let onCopyLazyToolOutput {
                    addItem(String(localized: "Copy Output"), systemImage: "doc.plaintext") {
                        onCopyLazyToolOutput(tool.id)
                    }
                }
            }

        case .diffFile(let turnID, let diffID):
            if let turn = turnByID[turnID],
               let diff = turn.mergedDiffs.first(where: { $0.id == diffID }) {
                addItem(String(localized: "View Diff"), systemImage: "arrow.left.arrow.right") {
                    onAction(.openDiff(turnID: turnID, diffID: diffID))
                }
                let resolvedURL = AgentMarkdownFileLinker.resolveExistingFileURL(
                    diff.filePath,
                    workingDirectory: workingDirectory
                )
                if let resolvedURL {
                    addItem(String(localized: "Preview File"), systemImage: "doc.text.magnifyingglass") {
                        AgentMarkdownHostActions.presentFilePreview(resolvedURL)
                    }
                    addItem(String(localized: "Reveal in Finder"), systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([resolvedURL])
                    }
                }
                menu.addItem(.separator())
                if let resolvedURL {
                    addItem(String(localized: "Copy Path"), systemImage: "doc.on.doc") {
                        AgentSessionClipboard.copy(resolvedURL.path(percentEncoded: false))
                    }
                }
                addItem(
                    resolvedURL != nil
                        ? String(localized: "Copy Relative Path")
                        : String(localized: "Copy Path"),
                    systemImage: "doc.on.doc"
                ) {
                    AgentSessionClipboard.copy(diff.filePath)
                }
                if !diff.patch.isEmpty {
                    addItem(String(localized: "Copy Diff Patch"), systemImage: "doc.plaintext") {
                        AgentSessionClipboard.copy(diff.patch)
                    }
                }
            }

        case .subagentRun(let turnID, let subagentID):
            let run = turnSubagentRuns[turnID]?.first(where: { $0.subagentID == subagentID })
            if run?.canOpen ?? true {
                addItem(String(localized: "Open subagent transcript"), systemImage: "arrow.up.right.square") {
                    onAction(.openSubagent(turnID: turnID, subagentID: subagentID))
                }
            }
            if let run, run.diffSummary.hasChanges {
                addItem(String(localized: "View Diff"), systemImage: "arrow.left.arrow.right") {
                    onAction(.openSubagentDiff(turnID: turnID, subagentID: subagentID))
                }
            }
            if !menu.items.isEmpty {
                menu.addItem(.separator())
            }
            addItem(String(localized: "Copy Subagent ID"), systemImage: "doc.on.doc") {
                AgentSessionActions.copySessionID(subagentID)
            }
            if let desc = run?.description, !desc.isEmpty {
                addItem(String(localized: "Copy Task Description"), systemImage: "doc.plaintext") {
                    AgentSessionClipboard.copy(desc)
                }
            }
            if let path = run?.transcriptPath,
               let transcriptURL = AgentHistoryBatchOperations.resolvedFileURL(for: path) {
                menu.addItem(.separator())
                addItem(String(localized: "Reveal Transcript in Finder"), systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([transcriptURL])
                }
            }

        case .checklist(let turnID):
            if let checklist = turnChecklists[turnID] {
                let isExpanded = expansionState.isChecklistExpanded(turnID: turnID, checklist: checklist)
                addItem(
                    isExpanded ? String(localized: "Collapse checklist") : String(localized: "Expand checklist"),
                    systemImage: isExpanded ? "chevron.up" : "chevron.down"
                ) {
                    onAction(.toggleChecklistCard(turnID: turnID))
                }
                menu.addItem(.separator())
                addItem(String(localized: "Copy Checklist as Markdown"), systemImage: "checklist") {
                    onAction(.copyChecklistMarkdown(turnID: turnID))
                }
            }

        case .checklistStep(let turnID, let stepIndex):
            if let checklist = turnChecklists[turnID] {
                if checklist.steps.indices.contains(stepIndex) {
                    addItem(String(localized: "Copy Step"), systemImage: "doc.on.doc") {
                        onAction(.copyChecklistStep(turnID: turnID, stepIndex: stepIndex))
                    }
                }
                addItem(String(localized: "Copy Checklist as Markdown"), systemImage: "checklist") {
                    onAction(.copyChecklistMarkdown(turnID: turnID))
                }
                menu.addItem(.separator())
                addItem(String(localized: "Collapse checklist"), systemImage: "chevron.up") {
                    onAction(.toggleChecklistCard(turnID: turnID))
                }
            }

        case .canvas:
            break
        }

        if !menu.items.isEmpty {
            menu.addItem(.separator())
        }
        addItem(String(localized: "Select All"), systemImage: "selection.pin.in.out") {
            onSelectAll()
        }

        return menu
    }

    private static func findAssistantMarkdown(
        turn: AgentConversationTurn?,
        blockID: String
    ) -> String? {
        guard let turn else { return nil }
        for block in CodexTurnTimelineBuilder.build(turn: turn) {
            if case .assistantMessage(let id, let message, _, _) = block, id == blockID {
                return message.text
            }
        }
        return turn.responses.last?.text
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, action: @escaping () -> Void) {
        self.handler = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func invoke() {
        handler()
    }
}
