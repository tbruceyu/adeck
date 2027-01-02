import ImageIO
import PhotosUI
import SwiftUI
import UIKit

enum AgentImageAttachmentProcessor {
    static let maximumDimension: CGFloat = 1_600
    static let maximumByteCount = 200_000

    /// Downsamples directly via `CGImageSourceCreateThumbnailAtIndex` to avoid
    /// allocating a full-resolution RGBA bitmap (e.g., ~48 MB for a 12 MP photo)
    /// while preserving EXIF orientation cleanly.
    static func process(_ sourceData: Data) throws -> RemoteAgentAttachment {
        var image: UIImage
        if let downsampled = downsampleFromData(sourceData, maximumDimension: maximumDimension) {
            image = flattenOpaqueIfNeeded(downsampled)
        } else if let source = UIImage(data: sourceData) {
            image = resized(source, maximumDimension: maximumDimension)
        } else {
            throw ProcessingError.invalidImage
        }

        for _ in 0..<10 {
            if let data = compressed(image), data.count <= maximumByteCount {
                return RemoteAgentAttachment(filename: "image.jpg", mediaType: "image/jpeg", data: data)
            }
            let nextDimension = max(64, max(image.size.width, image.size.height) * 0.75)
            guard nextDimension < max(image.size.width, image.size.height) else { break }
            image = resized(image, maximumDimension: nextDimension)
        }
        throw ProcessingError.couldNotCompress
    }

    /// Encodes, compresses, and pre-decodes a `UIImage` (camera / paste / annotation)
    /// completely off `@MainActor` so the UI never hitches on JPEG compression.
    static func processUIImage(_ image: UIImage) async throws -> (attachment: RemoteAgentAttachment, preview: UIImage) {
        try await Task.detached(priority: .userInitiated) {
            guard let rawData = image.jpegData(compressionQuality: 0.9) ?? image.pngData() else {
                throw ProcessingError.invalidImage
            }
            let processed = try process(rawData)
            let decoded = downsampleFromData(processed.data, maximumDimension: 640)
                ?? UIImage(data: processed.data)
                ?? image
            let preview = decoded.preparingForDisplay() ?? decoded
            return (processed, preview)
        }.value
    }

    /// Processes raw image `Data` and returns a pre-decoded preview image off `@MainActor`.
    static func processDataWithPreview(_ sourceData: Data) async throws -> (attachment: RemoteAgentAttachment, preview: UIImage) {
        try await Task.detached(priority: .userInitiated) {
            let processed = try process(sourceData)
            guard let decoded = downsampleFromData(processed.data, maximumDimension: 640)
                ?? UIImage(data: processed.data) else {
                throw ProcessingError.invalidImage
            }
            let preview = decoded.preparingForDisplay() ?? decoded
            return (processed, preview)
        }.value
    }

    private static func downsampleFromData(_ data: Data, maximumDimension: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: max(64, Int(maximumDimension.rounded())),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
    }

    private static func flattenOpaqueIfNeeded(_ image: UIImage) -> UIImage {
        guard let alpha = image.cgImage?.alphaInfo else { return image }
        switch alpha {
        case .none, .noneSkipFirst, .noneSkipLast:
            return image
        default:
            return resized(image, maximumDimension: max(image.size.width, image.size.height))
        }
    }

    private static func compressed(_ image: UIImage) -> Data? {
        var lower: CGFloat = 0.02
        var upper: CGFloat = 0.88
        var best: Data?
        for _ in 0..<9 {
            let quality = (lower + upper) / 2
            guard let candidate = image.jpegData(compressionQuality: quality) else { return nil }
            if candidate.count <= maximumByteCount {
                best = candidate
                lower = quality
            } else {
                upper = quality
            }
        }
        return best ?? image.jpegData(compressionQuality: 0.02)
    }

    private static func resized(_ image: UIImage, maximumDimension: CGFloat) -> UIImage {
        let sourceSize = image.size
        let scale = min(1, maximumDimension / max(sourceSize.width, sourceSize.height))
        let targetSize = CGSize(
            width: max(1, floor(sourceSize.width * scale)),
            height: max(1, floor(sourceSize.height * scale))
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: targetSize, format: format).image { context in
            UIColor.white.setFill()
            context.cgContext.fill(CGRect(origin: .zero, size: targetSize))
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    enum ProcessingError: Error {
        case invalidImage
        case couldNotCompress
    }
}

struct AgentRootView: View {
    @ObservedObject var store: MobileStore
    private let agents: MobileAgentObserver
    private let bots: MobileBotObserver
    @Environment(\.scenePhase) private var scenePhase

    init(store: MobileStore) {
        self.store = store
        agents = store.agents
        bots = store.bots
    }

    var body: some View {
        CodexWorkspaceShellView(store: store)
            .task(id: streamKey) { startStream() }
        .onChange(of: deviceIDs) { _, ids in
            if let selectedDeviceID = store.selectedDeviceID, !ids.contains(selectedDeviceID) {
                store.selectedDeviceID = nil
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                startStream()
            }
        }
    }

    private var deviceIDs: [String] {
        store.devices.map(\.id).sorted()
    }

    private var streamKey: String {
        let selected = store.devices.first(where: { $0.id == store.selectedDeviceID })
        let selectedOnline = selected?.online == true ? "1" : "0"
        let selectedE2EE = selected?.supportsEncryptedDeviceChannel == true ? "1" : "0"
        return [store.activeAccountID ?? "", store.selectedDeviceID ?? "", selectedOnline, selectedE2EE]
            .joined(separator: "|")
    }

    private func startStream() {
        store.startPresence()
        guard let api = store.api, let selectedDeviceID = store.selectedDeviceID else {
            store.deviceChannel.disconnect()
            agents.stop()
            bots.stop(clear: false)
            return
        }
        store.deviceChannel.updateDevices(store.devices, selectedDeviceID: selectedDeviceID, api: api)
        bots.start(api: api, deviceID: selectedDeviceID)
        if store.devices.first(where: { $0.id == selectedDeviceID })?.online == true {
            agents.start(api: api, deviceIDs: [selectedDeviceID])
        } else {
            // Preserve cached threads & saved history when the selected remote host goes offline
            // so users can keep reading past sessions instead of facing a blank sidebar.
            agents.markDeviceOfflinePreservingCache(deviceID: selectedDeviceID)
        }
    }
}

struct AgentSlashCommandOption: Identifiable, Hashable {
    let name: String
    let description: String
    let insertsSpace: Bool

    init(name: String, description: String, insertsSpace: Bool = true) {
        self.name = name
        self.description = description
        self.insertsSpace = insertsSpace
    }

    var id: String { name }
}

struct SlashCommandPickerSheet: View {
    let commands: [AgentSlashCommandOption]
    let select: (AgentSlashCommandOption) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var filteredCommands: [AgentSlashCommandOption] {
        guard !searchText.isEmpty else { return commands }
        let query = searchText.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return commands.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.description.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Availability depends on the current Agent.")
                        .font(.footnote)
                        .foregroundStyle(Theme.textSecondary)
                }
                Section {
                    ForEach(filteredCommands) { command in
                        Button {
                            select(command)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("/\(command.name)")
                                    .font(.headline.monospaced())
                                    .foregroundStyle(Theme.textPrimary)
                                Text(command.description)
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle("Slash Commands")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Search commands")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

struct SkillPickerSheet: View {
    let skills: [RemoteAgentSkill]
    let select: (RemoteAgentSkill) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var filteredSkills: [RemoteAgentSkill] {
        guard !searchText.isEmpty else { return skills }
        return skills.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || $0.description.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if filteredSkills.isEmpty {
                    if searchText.isEmpty {
                        ContentUnavailableView(
                            "No skills available",
                            systemImage: "wand.and.sparkles",
                            description: Text("No skills match this Agent and workspace.")
                        )
                    } else {
                        ContentUnavailableView.search(text: searchText)
                    }
                } else {
                    List(filteredSkills) { skill in
                        Button {
                            select(skill)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("/\(skill.name.trimmingCharacters(in: CharacterSet(charactersIn: "/")))")
                                    .font(.headline)
                                    .foregroundStyle(Theme.textPrimary)
                                Text(skill.description)
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.textSecondary)
                                if let workspace = skill.workspace {
                                    Text(workspace)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(Theme.textTertiary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Theme.bg)
            .navigationTitle("Skills")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Search skills")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

struct AgentInboxView: View {
    @ObservedObject var store: MobileStore
    @ObservedObject private var observer: MobileAgentObserver
    @ObservedObject private var attentionInbox: MobileAttentionInboxStore
    let onSelectAgent: ((String) -> Void)?
    @State private var resolving: Set<String> = []
    @State private var unreadOnly = false
    @State private var error: String?

    init(store: MobileStore, onSelectAgent: ((String) -> Void)? = nil) {
        self.store = store
        self.onSelectAgent = onSelectAgent
        observer = store.agents
        attentionInbox = store.attentionInbox
    }

    private var waitingAgents: [RemoteAgent] {
        attentionInbox.waitingAgentsWithoutPrompt(
            agents: observer.agents,
            prompts: observer.prompts
        )
    }

    private var displayedCompletions: [MobileAttentionCompletionItem] {
        attentionInbox.visibleCompletedItems.filter { item in
            !unreadOnly || !attentionInbox.isRead(item.id)
        }
    }

    private var isEmptyInbox: Bool {
        observer.prompts.isEmpty && waitingAgents.isEmpty && displayedCompletions.isEmpty
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    Picker("Inbox Filter", selection: $unreadOnly) {
                        Text("Needs You").tag(false)
                        Text("Unread").tag(true)
                    }
                    .pickerStyle(.segmented)

                    if let error {
                        ErrorBannerView(message: error, onDismiss: { self.error = nil })
                    }

                    if isEmptyInbox {
                        ContentUnavailableView(
                            unreadOnly ? "No unread items" : "Needs You is clear",
                            systemImage: "checkmark.circle",
                            description: Text(
                                unreadOnly
                                    ? "All finished turns have been read. Switch to Needs You to view recent items."
                                    : "Approvals, waiting questions, and finished turns appear here. Running agents and child workers stay out of your way."
                            )
                        )
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.top, 70)
                    } else {
                        if !observer.prompts.isEmpty {
                            sectionHeader("Action Required", count: observer.prompts.count, tint: Theme.attention)
                            ForEach(observer.prompts) { prompt in
                                PromptCard(prompt: prompt, busy: resolving.contains(prompt.id)) { decision, answer in
                                    Task { await resolve(prompt, decision: decision, answer: answer) }
                                }
                            }
                        }

                        if !waitingAgents.isEmpty {
                            sectionHeader("Waiting for Input", count: waitingAgents.count, tint: Theme.attention)
                            ForEach(waitingAgents) { agent in
                                Button {
                                    onSelectAgent?(agent.id)
                                } label: {
                                    HStack(spacing: 12) {
                                        IconTile(
                                            systemName: "questionmark.bubble.fill",
                                            size: 38,
                                            cornerRadius: 11,
                                            color: Theme.attention,
                                            fill: Theme.surfaceRaised
                                        )
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(agent.display_name)
                                                .font(.system(size: 14, weight: .bold))
                                                .foregroundStyle(Theme.textPrimary)
                                            Text(agent.taskSummary)
                                                .font(.system(size: 12))
                                                .foregroundStyle(Theme.textSecondary)
                                                .lineLimit(2)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(Theme.textTertiary)
                                    }
                                    .padding(14)
                                    .card()
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if !displayedCompletions.isEmpty {
                            sectionHeader("Finished Turns", count: displayedCompletions.count, tint: Theme.success)
                            ForEach(displayedCompletions) { item in
                                let isRead = attentionInbox.isRead(item.id)
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(spacing: 10) {
                                        Circle()
                                            .fill(isRead ? Theme.textTertiary.opacity(0.4) : Theme.accent)
                                            .frame(width: 8, height: 8)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.displayName)
                                                .font(.system(size: 14, weight: isRead ? .medium : .bold))
                                                .foregroundStyle(Theme.textPrimary)
                                            Text(item.title)
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(Theme.textSecondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Text(item.completedAt, style: .relative)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(Theme.textTertiary)
                                    }

                                    Text(item.summary)
                                        .font(.system(size: 12))
                                        .foregroundStyle(isRead ? Theme.textTertiary : Theme.textSecondary)
                                        .lineLimit(3)

                                    HStack(spacing: 12) {
                                        if observer.agents.contains(where: { $0.id == item.agentID }) {
                                            Button {
                                                attentionInbox.markRead(item.id)
                                                onSelectAgent?(item.agentID)
                                            } label: {
                                                Label("Open", systemImage: "arrow.up.right.square")
                                                    .font(.system(size: 11.5, weight: .semibold))
                                                    .foregroundStyle(Theme.textPrimary)
                                            }
                                            .buttonStyle(.plain)
                                        }

                                        Button {
                                            if isRead {
                                                attentionInbox.markUnread(item.id)
                                            } else {
                                                attentionInbox.markRead(item.id)
                                            }
                                        } label: {
                                            Text(isRead ? "Mark Unread" : "Mark Read")
                                                .font(.system(size: 11.5, weight: .medium))
                                                .foregroundStyle(Theme.textSecondary)
                                        }
                                        .buttonStyle(.plain)

                                        Spacer()

                                        Button(role: .destructive) {
                                            attentionInbox.clearCompleted(id: item.id)
                                        } label: {
                                            Image(systemName: "trash")
                                                .font(.system(size: 12))
                                                .foregroundStyle(Theme.textTertiary)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(Text("Clear finished item"))
                                    }
                                }
                                .padding(14)
                                .card(fill: isRead ? Theme.surface.opacity(0.65) : Theme.surface)
                            }
                        }
                    }
                }
                .padding(20)
            }
        }
        .navigationTitle("Needs You")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            if !attentionInbox.visibleCompletedItems.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            attentionInbox.markAllCompletedRead()
                        } label: {
                            Label("Mark All Finished Read", systemImage: "checkmark.circle")
                        }
                        Button(role: .destructive) {
                            attentionInbox.clearAllReadCompleted()
                        } label: {
                            Label("Clear Read Items", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
    }

    private func sectionHeader(_ title: LocalizedStringKey, count: Int, tint: Color) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Theme.textSecondary)
                .textCase(.uppercase)
            Text("\(count)")
                .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                .foregroundStyle(tint)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(tint.opacity(0.14))
                .clipShape(Capsule())
            Spacer()
        }
        .padding(.top, 4)
    }

    private func resolve(_ prompt: RemoteAgentPrompt, decision: String, answer: String?) async {
        guard !resolving.contains(prompt.id) else { return }
        resolving.insert(prompt.id)
        do {
            try await observer.resolve(prompt, decision: decision, answer: answer)
            error = nil
            MobileHaptics.success()
            // Keep disabled briefly until the Mac snapshot clears the prompt so double-taps cannot slip through.
            try? await Task.sleep(for: .milliseconds(600))
            resolving.remove(prompt.id)
        } catch {
            resolving.remove(prompt.id)
            self.error = error.localizedDescription
            MobileHaptics.error()
        }
    }
}

struct PromptCard: View {
    let prompt: RemoteAgentPrompt
    let busy: Bool
    let resolve: (String, String?) -> Void
    @State private var answer = ""
    @FocusState private var answerFocused: Bool

    private var trimmedAnswer: String {
        answer.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 10) {
                IconTile(
                    systemName: prompt.kind == .permission ? "shield.lefthalf.filled" : "questionmark.bubble",
                    size: 40,
                    cornerRadius: 13,
                    color: Theme.attention,
                    fill: Theme.surfaceRaised
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(prompt.title)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Theme.textPrimary)
                    Text(prompt.kind == .permission ? "Permission request" : "Agent question")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                if busy {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            Text(prompt.detail)
                .font(.system(size: 12, design: prompt.kind == .permission ? .monospaced : .default))
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
            if prompt.kind == .permission {
                HStack(spacing: 8) {
                    Button("Deny", role: .destructive) { resolve("deny", nil) }
                    Spacer()
                    Button("Always Allow") { resolve("always", nil) }
                    Button("Allow Once") { resolve("allow", nil) }
                        .buttonStyle(.borderedProminent)
                }
            } else if !prompt.is_secret {
                ForEach(prompt.options, id: \.self) { option in
                    Button(option) { resolve("answer", option) }
                        .buttonStyle(.bordered)
                }
                HStack {
                    TextField("Answer", text: $answer)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .center)
                        .contentShape(Rectangle())
                        .focused($answerFocused)
                        .submitLabel(.send)
                        .onTapGesture { answerFocused = true }
                        .onSubmit { submitAnswer() }
                    Button("Send") { submitAnswer() }
                        .disabled(trimmedAnswer.isEmpty)
                }
            } else {
                Label("Answer this secret question on your remote host.", systemImage: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(Theme.warning)
            }
        }
        .textSelection(.enabled)
        .padding(16)
        .card(fill: Theme.answerCardSurface, stroke: Theme.answerCardBorder)
        .disabled(busy)
        .opacity(busy ? 0.6 : 1.0)
    }

    private func submitAnswer() {
        let value = trimmedAnswer
        guard !value.isEmpty, !busy else { return }
        answerFocused = false
        resolve("answer", value)
    }
}
