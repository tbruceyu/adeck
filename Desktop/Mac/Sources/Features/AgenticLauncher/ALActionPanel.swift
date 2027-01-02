import AppKit
import AVFoundation
import QuickLookThumbnailing
import Speech
import SwiftUI
import Vision

/// Canonical action descriptor shared between the searchable `Cmd+K` Action Panel
/// and right-click context menus so both surfaces always stay in sync.
struct ALQuickAction: Identifiable {
    let id: String
    let title: String
    let systemImage: String
    let shortcut: String?
    let isDestructive: Bool
    let perform: () -> ALActionResult

    init(
        id: String,
        title: String,
        systemImage: String,
        shortcut: String? = nil,
        isDestructive: Bool = false,
        perform: @escaping () -> ALActionResult
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.shortcut = shortcut
        self.isDestructive = isDestructive
        self.perform = perform
    }
}

/// Raycast-style searchable `Cmd+K` Action Panel overlay anchored above the bottom bar.
struct ALActionPanelView: View {
    let itemTitle: String
    let actions: [ALQuickAction]
    @Binding var filter: String
    @Binding var selectedIndex: Int
    let onExecute: (ALQuickAction) -> Void
    let onDismiss: () -> Void
    @FocusState private var isFilterFocused: Bool

    private var filteredActions: [ALQuickAction] {
        Self.filterActions(actions, query: filter)
    }

    static func filterActions(_ actions: [ALQuickAction], query: String) -> [ALQuickAction] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return actions }
        return actions.compactMap { action -> (ALQuickAction, Int)? in
            guard let score = QPSearch.score(query: trimmed, candidate: action.title) else { return nil }
            return (action, score)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField(String(localized: "Search for actions…"), text: $filter)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($isFilterFocused)
                    .autoFocusOnAppear($isFilterFocused)
                if !filter.isEmpty {
                    Button {
                        filter = ""
                        isFilterFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.03))

            Rectangle()
                .fill(ALVisualStyle.hairline)
                .frame(height: 1)

            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(filteredActions.enumerated()), id: \.element.id) { idx, action in
                        let isSelected = idx == selectedIndex
                        Button {
                            onExecute(action)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: action.systemImage)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(action.isDestructive ? Color.red : (isSelected ? ALVisualStyle.accent : .secondary))
                                    .frame(width: 16)
                                Text(action.title)
                                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(action.isDestructive ? Color.red : .primary)
                                    .lineLimit(1)
                                Spacer(minLength: 10)
                                if let shortcut = action.shortcut, !shortcut.isEmpty {
                                    Text(shortcut)
                                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(
                                            Color.primary.opacity(0.06),
                                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        )
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                isSelected ? ALVisualStyle.selected : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            if hovering { selectedIndex = idx }
                        }
                    }
                    if filteredActions.isEmpty {
                        Text(String(localized: "No matching actions"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 14)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 240)

            Rectangle()
                .fill(ALVisualStyle.hairline)
                .frame(height: 1)

            HStack {
                Text(itemTitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(verbatim: "Esc")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .frame(width: 300)
        .background(.regularMaterial)
        .background(ALVisualStyle.commandPaletteBackground.opacity(0.92))
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(ALVisualStyle.outline, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.28), radius: 18, y: 8)
        .onChange(of: filter) { _, _ in
            selectedIndex = 0
        }
    }
}

/// Native Vision OCR helper for extracting text from clipboard images off the main thread.
enum ALImageOCR {
    nonisolated static func extractText(from url: URL) -> String? {
        guard let image = NSImage(contentsOf: url),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        let lines = (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first?.string
        }
        let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }
}

/// Extracts runnable fenced shell code blocks from Markdown replies so
/// `ALChatBubble` can offer one-click "Run in Terminal" actions.
enum ALMarkdownCodeBlocks {
    private static let shellLanguages: Set<String> = [
        "sh", "bash", "zsh", "shell", "console", "terminal",
    ]

    static func extractShellCommands(from markdown: String) -> [String] {
        var commands: [String] = []
        let lines = markdown.components(separatedBy: .newlines)
        var inShellFence = false
        var currentLines: [String] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inShellFence {
                    let body = currentLines
                        .joined(separator: "\n")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !body.isEmpty {
                        commands.append(body)
                    }
                    currentLines.removeAll()
                    inShellFence = false
                } else {
                    let lang = String(trimmed.dropFirst(3))
                        .trimmingCharacters(in: .whitespaces)
                        .lowercased()
                    inShellFence = shellLanguages.contains(lang)
                    currentLines.removeAll()
                }
            } else if inShellFence {
                currentLines.append(line)
            }
        }
        return commands
    }
}

/// Native macOS Speech-to-Text controller for dictating prompts directly into AgenticLauncher.
@MainActor
final class ALVoiceDictation: ObservableObject {
    static let shared = ALVoiceDictation()

    @Published private(set) var isListening = false

    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var speechRecognizer: SFSpeechRecognizer?

    private init() {}

    func toggle(
        onText: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        if isListening {
            stop()
            return
        }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                guard status == .authorized else {
                    onError(String(localized: "Enable Speech Recognition permission in System Settings"))
                    return
                }
                self.beginSession(onText: onText, onError: onError)
            }
        }
    }

    func stop() {
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        audioEngine = nil
        recognitionRequest = nil
        recognitionTask = nil
        isListening = false
    }

    private func beginSession(
        onText: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        stop()
        guard let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(),
              recognizer.isAvailable else {
            onError(String(localized: "Speech recognition is unavailable"))
            return
        }
        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0 else {
            onError(String(localized: "No microphone input available"))
            return
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            onError(error.localizedDescription)
            return
        }

        speechRecognizer = recognizer
        audioEngine = engine
        recognitionRequest = request
        isListening = true

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.isListening else { return }
                if let result {
                    onText(result.bestTranscription.formattedString)
                    if result.isFinal {
                        self.stop()
                    }
                } else if error != nil {
                    self.stop()
                }
            }
        }
    }
}

/// Preview pane for File Search items: QuickLook thumbnail, file metadata, and quick actions.
struct ALFilePreviewPane: View {
    let path: String
    let onOpen: () -> Void
    let onReveal: () -> Void
    let onOpenInTerminal: () -> Void
    let onCopyPath: () -> Void
    let onAskAdeckDaemon: () -> Void

    @State private var thumbnail: NSImage?
    @State private var sizeText: String = ""
    @State private var modifiedText: String = ""
    @State private var isDirectory = false
    @State private var copiedImageFeedback = false
    @State private var copiedImageResetTask: Task<Void, Never>?

    private var isImageFile: Bool {
        !isDirectory && AgentComposerAttachmentStore.isImageURL(URL(fileURLWithPath: path))
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(maxWidth: 180, maxHeight: 140)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .contextMenu {
                            if isImageFile {
                                Button {
                                    copyPreviewImage()
                                } label: {
                                    Label(String(localized: "Copy Image"), systemImage: "doc.on.doc")
                                }
                                Divider()
                            }
                            Button(action: onOpen) {
                                Label(String(localized: "Open"), systemImage: "eye")
                            }
                            Button(action: onReveal) {
                                Label(String(localized: "Reveal in Finder"), systemImage: "folder")
                            }
                            Button(action: onCopyPath) {
                                Label(String(localized: "Copy Path"), systemImage: "link")
                            }
                        }
                } else {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 72, height: 72)
                }
                Text((path as NSString).lastPathComponent)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text((path as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(ALVisualStyle.hairline)
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                if !sizeText.isEmpty {
                    HStack {
                        Text(String(localized: "Size"))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(sizeText)
                    }
                    .font(.system(size: 11.5))
                }
                if !modifiedText.isEmpty {
                    HStack {
                        Text(String(localized: "Modified"))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(modifiedText)
                    }
                    .font(.system(size: 11.5))
                }
                HStack(spacing: 8) {
                    Button(String(localized: "Open"), action: onOpen)
                    if isImageFile {
                        Button(
                            copiedImageFeedback
                                ? String(localized: "Copied")
                                : String(localized: "Copy Image"),
                            action: copyPreviewImage
                        )
                    }
                    Button(String(localized: "Reveal"), action: onReveal)
                    Button(String(localized: "Terminal"), action: onOpenInTerminal)
                    Button(String(localized: "Ask AI"), action: onAskAdeckDaemon)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 6)
            }
            .padding(14)
        }
        .background(ALVisualStyle.raised)
        .task(id: path) {
            thumbnail = nil
            sizeText = ""
            modifiedText = ""
            copiedImageFeedback = false
            copiedImageResetTask?.cancel()
            copiedImageResetTask = nil
            let url = URL(fileURLWithPath: path)
            let attrs = await Task.detached(priority: .utility) { () -> (Bool, String, String) in
                var isDir: ObjCBool = false
                FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let sizeStr = vals?.fileSize.map {
                    ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
                } ?? (isDir.boolValue ? String(localized: "Folder") : "")
                let modStr = vals?.contentModificationDate.map {
                    DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short)
                } ?? ""
                return (isDir.boolValue, sizeStr, modStr)
            }.value
            guard !Task.isCancelled else { return }
            isDirectory = attrs.0
            sizeText = attrs.1
            modifiedText = attrs.2

            let request = QLThumbnailGenerator.Request(
                fileAt: url,
                size: CGSize(width: 240, height: 180),
                scale: NSScreen.main?.backingScaleFactor ?? 2.0,
                representationTypes: .thumbnail
            )
            if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) {
                guard !Task.isCancelled else { return }
                thumbnail = rep.nsImage
            }
        }
        .onDisappear {
            copiedImageResetTask?.cancel()
            copiedImageResetTask = nil
        }
    }

    private func copyPreviewImage() {
        let url = URL(fileURLWithPath: path)
        guard AdeckImageClipboard.copyImage(at: url) else { return }
        copiedImageFeedback = true
        copiedImageResetTask?.cancel()
        copiedImageResetTask = Task {
            try? await Task.sleep(for: .milliseconds(1350))
            guard !Task.isCancelled else { return }
            copiedImageFeedback = false
        }
    }
}

/// Canonical action builder shared by both the `Cmd+K` Action Panel and
/// right-click `.contextMenu` across every launcher item kind.
@MainActor
enum ALQuickActionsBuilder {
    static func primaryLabel(for item: ALItem) -> String {
        switch item.kind {
        case .command, .commandCompletion: return String(localized: "Run")
        case .agentPrompt: return String(localized: "Ask AI")
        case .skill, .contextMention: return String(localized: "Insert")
        case .app, .clipboardHistory, .commandHistory, .conversations, .conversation, .file, .note, .quicklink:
            return String(localized: "Open")
        case .unifiedSession:
            return String(localized: "Open Visual View")
        case .liveTerminal, .openWindow: return String(localized: "Switch")
        case .clipboard: return String(localized: "Paste")
        case .snippet: return String(localized: "Copy Expansion")
        case .calculator: return String(localized: "Copy Answer")
        case .directory:
            return item.id == "dir-picker"
                ? String(localized: "Choose", comment: "AgenticLauncher: choose folder action")
                : String(localized: "Use", comment: "AgenticLauncher: use directory action")
        case .catalog, .systemAction, .windowCommand, .customCommand:
            return String(localized: "Run")
        case .fileSearchQuery, .webSearchQuery, .searchAllSessions:
            return String(localized: "Search")
        case .uninstall:
            return String(localized: "Uninstall App")
        case .askAIAgent, .askAIModel, .askAIClaudePermissionMode:
            return String(localized: "Use", comment: "AgenticLauncher: use this agent, model, or permission mode")
        }
    }

    static func actions(
        for item: ALItem,
        vm: ALViewModel,
        onOpenInAdeckDaemon: @escaping (String?) -> Void,
        onDismiss: @escaping () -> Void
    ) -> [ALQuickAction] {
        var list: [ALQuickAction] = [
            ALQuickAction(
                id: "primary",
                title: primaryLabel(for: item),
                systemImage: "return",
                shortcut: "⏎"
            ) {
                vm.selectedID = item.id
                return vm.performPrimaryAction()
            },
        ]

        switch item.kind {
        case .agentPrompt:
            list.append(ALQuickAction(
                id: "nl2sh",
                title: String(localized: "Generate Shell Command"),
                systemImage: "terminal",
                shortcut: "⌘⏎"
            ) {
                vm.synthesizeShellCommand(item.payload)
            })
            list.append(ALQuickAction(
                id: "configure-agent",
                title: String(localized: "Configure Agent & Model"),
                systemImage: "slider.horizontal.3",
                shortcut: "⌘M"
            ) {
                vm.selectedID = item.id
                vm.openAskAIOptions()
                return .inserted
            })
            list.append(ALQuickAction(
                id: "open-adeck-daemon",
                title: String(localized: "Open Bots"),
                systemImage: "sparkles"
            ) {
                onOpenInAdeckDaemon(nil)
                return .inserted
            })
            list.append(ALQuickAction(
                id: "open-adeck-daemon-settings",
                title: String(localized: "Open Bots Settings"),
                systemImage: "gearshape"
            ) {
                onDismiss()
                AdeckDaemonHubStatus.shared.openSettings(tab: .runtime)
                return .executed
            })

        case .unifiedSession:
            if let unified = vm.unifiedSessionItem(for: item.id) {
                switch unified.bucket {
                case .running:
                    list.append(ALQuickAction(
                        id: "unified-focus-terminal",
                        title: String(localized: "View in Terminal"),
                        systemImage: "terminal",
                        shortcut: "⌘⏎"
                    ) {
                        vm.performUnifiedSessionSecondaryAction(unified)
                        return .executed
                    })
                case .history:
                    list.append(ALQuickAction(
                        id: "unified-resume-terminal",
                        title: String(localized: "Resume in New Terminal"),
                        systemImage: "arrow.counterclockwise",
                        shortcut: "⌘⏎"
                    ) {
                        vm.performUnifiedSessionSecondaryAction(unified)
                        return .executed
                    })
                case .bot:
                    list.append(ALQuickAction(
                        id: "unified-open-bot",
                        title: String(localized: "Open in Bots"),
                        systemImage: "sparkles",
                        shortcut: "⌘⏎"
                    ) {
                        vm.performUnifiedSessionSecondaryAction(unified)
                        return .executed
                    })
                }
                let rawSessionID = unified.agentRecord?.id ?? unified.botSummary?.id ?? unified.id
                list.append(ALQuickAction(
                    id: "unified-copy-id",
                    title: String(localized: "Copy Session ID"),
                    systemImage: "doc.on.doc"
                ) {
                    QPPaster.copyText(rawSessionID)
                    vm.showCopiedToast()
                    return .inserted
                })
                if let cwd = unified.workingDirectoryIfExisting, !cwd.isEmpty {
                    list.append(ALQuickAction(
                        id: "unified-copy-cwd",
                        title: String(localized: "Copy Working Directory"),
                        systemImage: "folder"
                    ) {
                        QPPaster.copyText(cwd)
                        vm.showCopiedToast()
                        return .inserted
                    })
                }
            }

        case .conversation where !item.payload.isEmpty:
            list.append(ALQuickAction(
                id: "open-adeck-daemon",
                title: String(localized: "Open Bots"),
                systemImage: "sparkles"
            ) {
                onOpenInAdeckDaemon(item.payload)
                return .inserted
            })
            if let reply = vm.latestAssistantReply(forConversationID: item.payload), !reply.isEmpty {
                list.append(ALQuickAction(
                    id: "copy-last-reply",
                    title: String(localized: "Copy Last Reply"),
                    systemImage: "doc.on.doc",
                    shortcut: "⌘C"
                ) {
                    QPPaster.copyText(reply)
                    vm.showCopiedToast()
                    return .inserted
                })
            }
            list.append(ALQuickAction(
                id: "copy-session-id",
                title: String(localized: "Copy Session ID"),
                systemImage: "number"
            ) {
                QPPaster.copyText(item.payload)
                vm.showCopiedToast()
                return .inserted
            })

        case .calculator:
            list.append(ALQuickAction(
                id: "copy-qa",
                title: String(localized: "Copy Question and Answer"),
                systemImage: "doc.on.doc",
                shortcut: "⇧⌘C"
            ) {
                vm.selectedID = item.id
                _ = vm.copyCalculatorQuestionAndAnswer()
                return .inserted
            })
            list.append(ALQuickAction(
                id: "copy-expr",
                title: String(localized: "Copy Expression"),
                systemImage: "function"
            ) {
                vm.selectedID = item.id
                _ = vm.copyCalculatorExpression()
                return .inserted
            })
            if item.id == "calculator" {
                list.append(ALQuickAction(
                    id: "calc-history",
                    title: String(localized: "Show History"),
                    systemImage: "clock.arrow.circlepath",
                    shortcut: "⇧⌘H"
                ) {
                    vm.selectedID = item.id
                    vm.openCalculatorHistory()
                    return .inserted
                })
            }
            list.append(ALQuickAction(
                id: "put-answer",
                title: String(localized: "Put Answer in Search Bar"),
                systemImage: "arrow.up.left",
                shortcut: "⇧⌘⏎"
            ) {
                vm.selectedID = item.id
                vm.putCalculatorAnswerInSearchBar()
                return .inserted
            })

        case .app:
            list.append(ALQuickAction(
                id: "reveal-app",
                title: String(localized: "Reveal in Finder"),
                systemImage: "folder"
            ) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.payload)])
                return .executed
            })
            list.append(ALQuickAction(
                id: "copy-app-path",
                title: String(localized: "Copy Path"),
                systemImage: "doc.on.doc",
                shortcut: "⌘C"
            ) {
                QPPaster.copyText(item.payload)
                vm.showCopiedToast()
                return .inserted
            })
            let isFav = QPFavorites.contains(item.payload)
            list.append(ALQuickAction(
                id: "pin-app",
                title: isFav ? String(localized: "Unpin Favorite") : String(localized: "Pin Favorite"),
                systemImage: isFav ? "star.slash" : "star"
            ) {
                vm.toggleFavorite(path: item.payload)
                return .inserted
            })
            if QPAppActions.isRunning(path: item.payload) {
                list.append(ALQuickAction(
                    id: "quit-app",
                    title: String(localized: "Quit App"),
                    systemImage: "xmark.circle"
                ) {
                    vm.quitApp(path: item.payload)
                    return .inserted
                })
            }
            list.append(ALQuickAction(
                id: "uninstall-app",
                title: String(localized: "Uninstall App"),
                systemImage: "trash",
                isDestructive: true
            ) {
                QPUninstall.uninstall(appPath: item.payload)
                return .executed
            })

        case .file:
            list.append(ALQuickAction(
                id: "reveal-file",
                title: String(localized: "Reveal in Finder"),
                systemImage: "folder"
            ) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.payload)])
                return .executed
            })
            list.append(ALQuickAction(
                id: "open-file-terminal",
                title: String(localized: "Open Folder in Terminal"),
                systemImage: "terminal"
            ) {
                var isDir: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: item.payload, isDirectory: &isDir)
                let folder = (exists && isDir.boolValue)
                    ? item.payload
                    : (item.payload as NSString).deletingLastPathComponent
                let escaped = folder.replacingOccurrences(of: "'", with: "'\\''")
                return vm.runCommandInLauncherTerminal("cd '\(escaped)' && ls", cwd: folder)
            })
            list.append(ALQuickAction(
                id: "copy-file-path",
                title: String(localized: "Copy Path"),
                systemImage: "doc.on.doc",
                shortcut: "⌘C"
            ) {
                QPPaster.copyText(item.payload)
                vm.showCopiedToast()
                return .inserted
            })
            list.append(ALQuickAction(
                id: "ask-file-ai",
                title: String(localized: "Ask Bot About File"),
                systemImage: "sparkles"
            ) {
                vm.startAdeckDaemonPrompt(String(localized: "Inspect and explain this file: ") + item.payload)
            })

        case .note:
            list.append(ALQuickAction(
                id: "rename-note",
                title: String(localized: "Rename Note"),
                systemImage: "pencil"
            ) {
                vm.renameNote(path: item.payload)
                return .inserted
            })
            list.append(ALQuickAction(
                id: "reveal-note",
                title: String(localized: "Reveal in Finder"),
                systemImage: "folder"
            ) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.payload)])
                return .executed
            })
            list.append(ALQuickAction(
                id: "copy-note-path",
                title: String(localized: "Copy Path"),
                systemImage: "doc.on.doc",
                shortcut: "⌘C"
            ) {
                QPPaster.copyText(item.payload)
                vm.showCopiedToast()
                return .inserted
            })
            list.append(ALQuickAction(
                id: "delete-note",
                title: String(localized: "Move to Trash"),
                systemImage: "trash",
                shortcut: "⌘⌫",
                isDestructive: true
            ) {
                vm.deleteNote(path: item.payload)
                return .inserted
            })

        case .command, .commandCompletion:
            list.append(ALQuickAction(
                id: "copy-command",
                title: String(localized: "Copy Command"),
                systemImage: "doc.on.doc",
                shortcut: "⌘C"
            ) {
                QPPaster.copyText(item.payload.isEmpty ? item.title : item.payload)
                vm.showCopiedToast()
                return .inserted
            })
            list.append(ALQuickAction(
                id: "edit-command",
                title: String(localized: "Edit in Search Bar"),
                systemImage: "pencil"
            ) {
                vm.page = .root
                vm.query = item.payload.isEmpty ? item.title : item.payload
                return .inserted
            })
            list.append(ALQuickAction(
                id: "explain-command",
                title: String(localized: "Explain Command with Bot"),
                systemImage: "sparkles"
            ) {
                let cmd = item.payload.isEmpty ? item.title : item.payload
                return vm.startAdeckDaemonPrompt(String(localized: "Explain what this shell command does and any risks:\n\n```sh\n") + cmd + "\n```")
            })

        case .quicklink:
            let dest = QPQuicklinks.all()
                .first(where: { $0.id == item.payload || "qp-link:\($0.id)" == item.id })?
                .destination ?? item.subtitle ?? ""
            if !dest.isEmpty {
                list.append(ALQuickAction(
                    id: "copy-url",
                    title: String(localized: "Copy URL"),
                    systemImage: "doc.on.doc",
                    shortcut: "⌘C"
                ) {
                    QPPaster.copyText(dest)
                    vm.showCopiedToast()
                    return .inserted
                })
            }
            list.append(ALQuickAction(
                id: "edit-quicklink",
                title: String(localized: "Edit Quicklink"),
                systemImage: "pencil"
            ) {
                vm.editQuicklink(id: item.payload)
                return .inserted
            })
            list.append(ALQuickAction(
                id: "delete-quicklink",
                title: String(localized: "Delete Quicklink"),
                systemImage: "trash",
                shortcut: "⌘⌫",
                isDestructive: true
            ) {
                vm.deleteQuicklink(id: item.payload)
                return .inserted
            })

        case .customCommand:
            let command = QPCustomCommands.all()
                .first(where: { $0.id == item.payload })?
                .command ?? item.subtitle ?? ""
            if !command.isEmpty {
                list.append(ALQuickAction(
                    id: "copy-custom-cmd",
                    title: String(localized: "Copy Command"),
                    systemImage: "doc.on.doc",
                    shortcut: "⌘C"
                ) {
                    QPPaster.copyText(command)
                    vm.showCopiedToast()
                    return .inserted
                })
            }
            list.append(ALQuickAction(
                id: "edit-custom-cmd",
                title: String(localized: "Edit Custom Command"),
                systemImage: "pencil"
            ) {
                vm.editCustomCommand(id: item.payload)
                return .inserted
            })
            list.append(ALQuickAction(
                id: "delete-custom-cmd",
                title: String(localized: "Delete Custom Command"),
                systemImage: "trash",
                shortcut: "⌘⌫",
                isDestructive: true
            ) {
                vm.deleteCustomCommand(id: item.payload)
                return .inserted
            })

        case .snippet:
            list.append(ALQuickAction(
                id: "edit-snippet",
                title: String(localized: "Edit Snippet"),
                systemImage: "pencil"
            ) {
                vm.beginSnippetEditing(itemID: item.id)
                return .inserted
            })
            list.append(ALQuickAction(
                id: "delete-snippet",
                title: String(localized: "Delete Snippet"),
                systemImage: "trash",
                shortcut: "⌘⌫",
                isDestructive: true
            ) {
                vm.deleteSnippet(itemID: item.id)
                return .inserted
            })

        case .clipboard:
            list.append(ALQuickAction(
                id: "paste-plain",
                title: String(localized: "Paste as Plain Text"),
                systemImage: "text.alignleft",
                shortcut: "⇧⏎"
            ) {
                vm.pasteClipboardPlainText(item)
            })
            list.append(ALQuickAction(
                id: "copy-clip",
                title: String(localized: "Copy to Clipboard"),
                systemImage: "doc.on.clipboard",
                shortcut: "⌘C"
            ) {
                vm.selectedID = item.id
                _ = vm.copyClipboardItem(item)
                return .inserted
            })
            let pinned = ALClipboardPins.isPinned(item.id)
            list.append(ALQuickAction(
                id: "pin-clip",
                title: pinned ? String(localized: "Unpin") : String(localized: "Pin"),
                systemImage: pinned ? "pin.slash" : "pin"
            ) {
                vm.toggleClipboardPin(item)
                return .inserted
            })
            if item.clipboardContentType == .image {
                list.append(ALQuickAction(
                    id: "ocr-clip",
                    title: String(localized: "Extract Text (OCR)"),
                    systemImage: "text.viewfinder"
                ) {
                    vm.extractTextFromClipboardImage(item)
                    return .inserted
                })
            } else if !item.payload.isEmpty {
                list.append(ALQuickAction(
                    id: "send-clip-ai",
                    title: String(localized: "Send to Bot"),
                    systemImage: "sparkles"
                ) {
                    vm.startAdeckDaemonPrompt(item.payload)
                })
            }
            if let fileURL = vm.clipboardFileURL(for: item) {
                list.append(ALQuickAction(
                    id: "copy-clip-path",
                    title: String(localized: "Copy Path"),
                    systemImage: "doc.on.doc"
                ) {
                    QPPaster.copyText(fileURL.path)
                    vm.showCopiedToast()
                    return .inserted
                })
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    list.append(ALQuickAction(
                        id: "reveal-clip",
                        title: String(localized: "Reveal in Finder"),
                        systemImage: "folder"
                    ) {
                        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                        return .executed
                    })
                }
            }
            list.append(ALQuickAction(
                id: "delete-clip",
                title: String(localized: "Delete Item"),
                systemImage: "trash",
                shortcut: "⌘⌫",
                isDestructive: true
            ) {
                vm.deleteClipboardItem(item)
                return .inserted
            })
            list.append(ALQuickAction(
                id: "clear-clip-all",
                title: String(localized: "Clear All Clipboard History"),
                systemImage: "trash.slash",
                isDestructive: true
            ) {
                vm.clearAllClipboardHistory()
                return .inserted
            })

        case .liveTerminal:
            switch ALLiveSessions.visualToggleMode(forSurfaceID: item.payload) {
            case .canSwitchToVisual:
                list.append(ALQuickAction(
                    id: "open-visual-agent-view",
                    title: String(localized: "Open Visual Agent View"),
                    systemImage: "sparkles",
                    shortcut: "⇧⌘E"
                ) {
                    vm.markSuppressRestorePreviousAppOnHide()
                    ALLiveSessions.toggleVisualView(forSurfaceID: item.payload)
                    return .executed
                })
            case .canSwitchToTerminal:
                list.append(ALQuickAction(
                    id: "view-in-terminal",
                    title: String(localized: "View in Terminal"),
                    systemImage: "terminal",
                    shortcut: "⇧⌘E"
                ) {
                    vm.markSuppressRestorePreviousAppOnHide()
                    ALLiveSessions.toggleVisualView(forSurfaceID: item.payload)
                    return .executed
                })
            case .hidden:
                break
            }
            list.append(ALQuickAction(
                id: "copy-surface-id",
                title: String(localized: "Copy Terminal ID"),
                systemImage: "doc.on.doc",
                shortcut: "⌘C"
            ) {
                QPPaster.copyText(item.payload)
                vm.showCopiedToast()
                return .inserted
            })

        default:
            break
        }

        return list
    }
}
