import AVFoundation
import Speech
import SwiftUI
import UIKit

// MARK: - Persistent Floating Dictation Manager

/// Manages voice dictation across screens so navigating between tabs, agents,
/// and the terminal never cuts off an active dictation session.
@MainActor
final class MobileDictationManager: ObservableObject {
    static let shared = MobileDictationManager()

    @Published private(set) var isListening = false
    @Published private(set) var transcript = ""
    @Published private(set) var error: String?

    /// Active destination closure registered by whichever composer or terminal
    /// screen is currently focused. In terminal Live mode, the receiver MUST
    /// insert the dictated text without appending Return (`\r`).
    var onInsertText: ((String) -> Void)?

    private var insertHandlerToken: UUID?
    private var liveFieldRead: (() -> String)?
    private var liveFieldWrite: ((String) -> Void)?
    private var liveBaseText = ""
    private var isStarting = false
    private var sessionToken = UUID()
    private var audioEngine: AVAudioEngine?
    private var audioSessionActive = false
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var interruptionObserver: NSObjectProtocol?

    private init() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isListening else { return }
                self.stop(commit: false, clearOutput: false)
            }
        }
    }

    /// Registers a commit-on-stop insert destination (used by Terminal Live PTY
    /// mode where already-written bytes cannot be replaced in place).
    @discardableResult
    func registerInsertHandler(_ handler: @escaping (String) -> Void) -> UUID {
        let token = UUID()
        insertHandlerToken = token
        onInsertText = handler
        liveFieldRead = nil
        liveFieldWrite = nil
        return token
    }

    /// Registers a live text-box destination so partial and final speech results
    /// stream directly into the active input field without any floating top banner.
    @discardableResult
    func registerLiveFieldHandler(
        read: @escaping () -> String,
        write: @escaping (String) -> Void
    ) -> UUID {
        let token = UUID()
        insertHandlerToken = token
        onInsertText = nil
        liveFieldRead = read
        liveFieldWrite = write
        return token
    }

    func unregisterInsertHandler(_ token: UUID?) {
        guard let token, insertHandlerToken == token else { return }
        if isListening || isStarting {
            stop(commit: false, clearOutput: true)
        }
        insertHandlerToken = nil
        onInsertText = nil
        liveFieldRead = nil
        liveFieldWrite = nil
        liveBaseText = ""
    }

    /// Merges live dictated text onto `base` cleanly — avoiding awkward spaces
    /// between CJK characters while separating adjacent ASCII words naturally.
    nonisolated static func mergedDictationText(base: String, dictated: String) -> String {
        let cleaned = dictated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return base }
        if base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return cleaned
        }
        guard let last = base.last, let first = cleaned.first else {
            return base + cleaned
        }
        if last.isWhitespace || last.isNewline {
            return base + cleaned
        }
        if last.isASCII && (last.isLetter || last.isNumber || last == "." || last == "," || last == "?" || last == "!")
            && first.isASCII && (first.isLetter || first.isNumber) {
            return "\(base) \(cleaned)"
        }
        return base + cleaned
    }

    func toggle() {
        if isListening || isStarting {
            // Live text fields already contain the latest partial transcript in place;
            // commit-only handlers (e.g. Terminal Live PTY) receive the finalized text on stop.
            let shouldCommitFinal = liveFieldWrite == nil
            stop(commit: shouldCommitFinal, clearOutput: true)
            MobileHaptics.light()
        } else {
            Task { await start() }
        }
    }

    func start() async {
        guard !isListening, !isStarting else { return }
        isStarting = true
        let token = UUID()
        sessionToken = token
        error = nil
        transcript = ""
        defer { isStarting = false }

        let speechAuth = await Self.requestSpeechAuthorization()
        guard sessionToken == token else { return }
        guard speechAuth == .authorized else {
            error = String(localized: "Speech recognition permission is required.")
            return
        }

        let micAllowed = await Self.requestMicrophonePermission()
        guard sessionToken == token else { return }
        guard micAllowed else {
            error = String(localized: "Microphone access is required for dictation.")
            return
        }

        guard let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            error = String(localized: "Speech recognizer is currently unavailable.")
            return
        }

        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
            audioSessionActive = true

            let engine = AVAudioEngine()
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = false
            }

            let inputNode = engine.inputNode
            let recordingFormat = inputNode.outputFormat(forBus: 0)
            guard recordingFormat.sampleRate > 0, recordingFormat.channelCount > 0 else {
                error = String(localized: "Audio input is currently unavailable.")
                stop(commit: false, clearOutput: false)
                return
            }

            self.recognizer = recognizer
            self.audioEngine = engine
            self.recognitionRequest = request

            // Install the tap from a nonisolated helper so Swift 6 does not bind
            // @MainActor isolation to the real-time CoreAudio callback thread.
            Self.installAudioTap(on: inputNode, format: recordingFormat, request: request)

            engine.prepare()
            try engine.start()

            self.transcript = ""
            self.liveBaseText = self.liveFieldRead?() ?? ""
            self.isListening = true
            MobileHaptics.light()

            recognitionTask = Self.makeRecognitionTask(
                recognizer: recognizer,
                request: request
            ) { [weak self] formatted, errorMessage in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionToken == token else { return }
                    if let formatted, self.isListening {
                        self.transcript = formatted
                        if let liveFieldWrite = self.liveFieldWrite {
                            liveFieldWrite(Self.mergedDictationText(base: self.liveBaseText, dictated: formatted))
                        }
                    }
                    if let errorMessage, self.isListening {
                        self.error = errorMessage
                        self.stop(commit: false, clearOutput: false)
                    }
                }
            }
        } catch {
            self.error = error.localizedDescription
            stop(commit: false, clearOutput: false)
        }
    }

    func insertCurrentTranscriptAndStop() {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        stop(commit: false, clearOutput: true)
        guard !text.isEmpty else { return }
        if let onInsertText {
            onInsertText(text)
            MobileHaptics.light()
        } else {
            UIPasteboard.general.string = text
            MobileHaptics.success()
        }
    }

    func dismissPill() {
        stop(commit: false, clearOutput: true)
    }

    func stop(commit: Bool, clearOutput: Bool = true) {
        let textToCommit = commit ? transcript.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        sessionToken = UUID()
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        audioEngine = nil
        recognitionRequest = nil
        recognitionTask = nil
        isListening = false
        liveBaseText = ""
        if clearOutput {
            transcript = ""
            error = nil
        }
        if audioSessionActive {
            audioSessionActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }

        if !textToCommit.isEmpty {
            onInsertText?(textToCommit)
        }
    }

    // Keep ObjC completion and real-time audio callbacks nonisolated so Swift 6
    // never injects @MainActor executor assertions on background TCC/CoreAudio threads.
    nonisolated static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    nonisolated static func requestMicrophonePermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    nonisolated static func installAudioTap(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        request: SFSpeechAudioBufferRecognitionRequest
    ) {
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1_024, format: format) { buffer, _ in
            request.append(buffer)
        }
    }

    nonisolated static func makeRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onUpdate: @escaping @Sendable (String?, String?) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, taskError in
            let formatted = result?.bestTranscription.formattedString
            let errorMessage = taskError?.localizedDescription
            onUpdate(formatted, errorMessage)
        }
    }
}

/// Persistent floating pill overlay shown while voice dictation is active.
/// Survives screen navigation so users can keep speaking while switching tabs.
struct FloatingDictationPill: View {
    @ObservedObject var manager = MobileDictationManager.shared

    var body: some View {
        if manager.isListening || !manager.transcript.isEmpty || manager.error != nil {
            HStack(spacing: 10) {
                Circle()
                    .fill(manager.isListening ? Theme.danger : Theme.textTertiary)
                    .frame(width: 9, height: 9)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        manager.error
                            ?? (manager.transcript.isEmpty
                                ? String(localized: "Listening…")
                                : manager.transcript)
                    )
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(manager.error != nil ? Theme.danger : Theme.textPrimary)
                    .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !manager.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        manager.insertCurrentTranscriptAndStop()
                    } label: {
                        Text("Insert")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Theme.accent)
                            .clipShape(Capsule())
                    }
                }

                Button {
                    manager.dismissPill()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(Theme.textSecondary)
                }
                .accessibilityLabel(Text("Stop dictation"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
            .background(Theme.surfaceRaised.opacity(0.92))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
            .padding(.horizontal, 16)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

// MARK: - Bidirectional Quick Commands Sheet

struct QuickCommandsSheet: View {
    @ObservedObject var store: MobileStore
    let deviceID: String
    let preferredKind: RemoteQuickCommandKind?
    let cwd: String?
    var canSend: Bool = true
    let onSelect: (RemoteQuickCommand) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var filterKind: RemoteQuickCommandKind?
    @State private var searchText = ""
    @State private var editingCommand: RemoteQuickCommand?
    @State private var showingEditor = false
    @State private var syncError: String?
    @State private var copiedCommandID: String?
    @State private var copiedResetTask: Task<Void, Never>?

    init(
        store: MobileStore,
        deviceID: String,
        preferredKind: RemoteQuickCommandKind? = nil,
        cwd: String? = nil,
        canSend: Bool = true,
        onSelect: @escaping (RemoteQuickCommand) -> Void
    ) {
        self.store = store
        self.deviceID = deviceID
        self.preferredKind = preferredKind
        self.cwd = cwd
        self.canSend = canSend
        self.onSelect = onSelect
        _filterKind = State(initialValue: preferredKind)
    }

    private var commands: [RemoteQuickCommand] {
        let base = store.quickCommands.commands(for: deviceID, kind: filterKind, cwd: cwd)
        guard !searchText.isEmpty else { return base }
        return base.filter {
            $0.title.localizedCaseInsensitiveContains(searchText)
                || $0.body.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Filter", selection: $filterKind) {
                    Text("All").tag(RemoteQuickCommandKind?.none)
                    Text("Terminal").tag(RemoteQuickCommandKind?.some(.terminal))
                    Text("Prompt").tag(RemoteQuickCommandKind?.some(.prompt))
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if let syncError {
                    ErrorBannerView(message: syncError, onDismiss: { self.syncError = nil })
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }

                if commands.isEmpty {
                    ContentUnavailableView(
                        "No Quick Commands",
                        systemImage: "bolt.horizontal",
                        description: Text("Add reusable terminal commands or agent prompts synced with your remote host.")
                    )
                    .foregroundStyle(Theme.textSecondary)
                } else {
                    List {
                        ForEach(commands) { command in
                            HStack(spacing: 12) {
                                Button {
                                    onSelect(command)
                                    MobileHaptics.light()
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Image(systemName: command.kind == .terminal ? "terminal" : "sparkles")
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(command.kind == .terminal ? Theme.success : Theme.accent)
                                            Text(command.title)
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(Theme.textPrimary)
                                            if command.kind == .terminal && !command.auto_enter {
                                                Text("No Enter")
                                                    .font(.system(size: 9.5, weight: .semibold))
                                                    .foregroundStyle(Theme.warning)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1.5)
                                                    .background(Theme.warning.opacity(0.15))
                                                    .clipShape(Capsule())
                                            }
                                        }
                                        Text(command.body)
                                            .font(.system(size: 12, design: command.kind == .terminal ? .monospaced : .default))
                                            .foregroundStyle(Theme.textSecondary)
                                            .lineLimit(2)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                                .disabled(!canSend)
                                .opacity(canSend ? 1.0 : 0.45)

                                Button {
                                    UIPasteboard.general.string = command.body
                                    MobileHaptics.success()
                                    copiedCommandID = command.id
                                    copiedResetTask?.cancel()
                                    copiedResetTask = Task {
                                        try? await Task.sleep(for: .seconds(1.4))
                                        guard !Task.isCancelled else { return }
                                        copiedCommandID = nil
                                    }
                                } label: {
                                    Image(systemName: copiedCommandID == command.id ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 13))
                                        .foregroundStyle(copiedCommandID == command.id ? Theme.success : Theme.textTertiary)
                                }
                                .buttonStyle(.plain)
                                .disabled(command.body.isEmpty)
                                .accessibilityLabel(Text("Copy command"))
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    Task { await delete(command) }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                Button {
                                    editingCommand = command
                                    showingEditor = true
                                } label: {
                                    Label("Edit", systemImage: "pencil")
                                }
                                .tint(Theme.accent)
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Theme.bg)
            .navigationTitle("Quick Commands")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Search commands")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        editingCommand = nil
                        showingEditor = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(Text("New Quick Command"))
                }
            }
            .sheet(isPresented: $showingEditor) {
                QuickCommandEditorSheet(
                    existing: editingCommand,
                    defaultKind: preferredKind ?? .terminal,
                    workspace: cwd
                ) { command in
                    Task { await save(command) }
                }
            }
        }
    }

    private func save(_ command: RemoteQuickCommand) async {
        let previous = store.quickCommands.commandsByDevice[deviceID]
        store.quickCommands.upsertLocal(command, for: deviceID)
        do {
            try await store.agents.upsertQuickCommand(command, deviceID: deviceID)
            syncError = nil
            MobileHaptics.success()
        } catch {
            if let previous {
                store.quickCommands.applyDesktopCommands(previous, for: deviceID)
            }
            syncError = error.localizedDescription
            MobileHaptics.error()
        }
    }

    private func delete(_ command: RemoteQuickCommand) async {
        let previous = store.quickCommands.commandsByDevice[deviceID]
        store.quickCommands.deleteLocal(id: command.id, for: deviceID)
        do {
            try await store.agents.deleteQuickCommand(id: command.id, deviceID: deviceID)
            syncError = nil
            MobileHaptics.light()
        } catch {
            if let previous {
                store.quickCommands.applyDesktopCommands(previous, for: deviceID)
            }
            syncError = error.localizedDescription
            MobileHaptics.error()
        }
    }
}

private struct QuickCommandEditorSheet: View {
    let existing: RemoteQuickCommand?
    let workspace: String?
    let onSave: (RemoteQuickCommand) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var bodyText: String
    @State private var kind: RemoteQuickCommandKind
    @State private var autoEnter: Bool
    @State private var scopeToWorkspace: Bool

    init(
        existing: RemoteQuickCommand?,
        defaultKind: RemoteQuickCommandKind,
        workspace: String?,
        onSave: @escaping (RemoteQuickCommand) -> Void
    ) {
        self.existing = existing
        self.workspace = workspace
        self.onSave = onSave
        _title = State(initialValue: existing?.title ?? "")
        _bodyText = State(initialValue: existing?.body ?? "")
        _kind = State(initialValue: existing?.kind ?? defaultKind)
        _autoEnter = State(initialValue: existing?.auto_enter ?? true)
        _scopeToWorkspace = State(initialValue: existing?.scope == "workspace")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Command") {
                    TextField("Title", text: $title)
                    Picker("Type", selection: $kind) {
                        Text("Terminal Command").tag(RemoteQuickCommandKind.terminal)
                        Text("Agent Prompt").tag(RemoteQuickCommandKind.prompt)
                    }
                    TextField("Command or prompt body…", text: $bodyText, axis: .vertical)
                        .lineLimit(3...8)
                }
                Section("Behavior") {
                    if kind == .terminal {
                        Toggle("Auto-press Enter in Terminal", isOn: $autoEnter)
                    }
                    if let workspace, workspace.hasPrefix("/") {
                        Toggle("Only for current workspace", isOn: $scopeToWorkspace)
                        if scopeToWorkspace {
                            Text(workspace)
                                .font(.caption.monospaced())
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle(existing == nil ? "New Quick Command" : "Edit Quick Command")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let cmd = RemoteQuickCommand(
                            id: existing?.id ?? UUID().uuidString.lowercased(),
                            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                            body: bodyText,
                            kind: kind,
                            auto_enter: kind == .terminal ? autoEnter : true,
                            scope: scopeToWorkspace && workspace?.hasPrefix("/") == true ? "workspace" : "global",
                            workspace: scopeToWorkspace && workspace?.hasPrefix("/") == true ? workspace : nil
                        )
                        onSave(cmd)
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
