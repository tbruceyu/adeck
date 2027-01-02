import Foundation
import SwiftUI
import UIKit

// MARK: - Multi-Media Composer Attachments (Images, Videos, Files)

enum CodexAttachmentTransferState: Equatable, Sendable {
    case preparing
    case uploading(bytesSent: UInt64, totalBytes: UInt64, transport: String)
    case ready
    case failed(message: String)

    var isInFlight: Bool {
        switch self {
        case .preparing, .uploading: true
        case .ready, .failed: false
        }
    }

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    var progressFraction: Double {
        switch self {
        case .preparing: return 0
        case .uploading(let sent, let total, _):
            guard total > 0 else { return 0 }
            return min(1.0, Double(sent) / Double(total))
        case .ready: return 1.0
        case .failed: return 0
        }
    }
}

enum CodexComposerAttachmentValidationError: Equatable, Sendable {
    case emptyFile(filename: String)
    case fileTooLarge(filename: String, actualBytes: UInt64, limitBytes: UInt64)
    case totalSizeExceeded(filename: String, projectedTotalBytes: UInt64, limitBytes: UInt64)
    case maxCountReached(limit: Int)

    var localizedMessage: String {
        switch self {
        case .emptyFile(let name):
            return String(format: String(localized: "“%@” is empty and cannot be attached."), name)
        case .fileTooLarge(let name, let actual, let limit):
            return String(
                format: String(localized: "“%@” (%@) exceeds the %@ per-file limit."),
                name,
                CodexComposerAttachmentLimits.formatByteCount(actual),
                CodexComposerAttachmentLimits.formatByteCount(limit)
            )
        case .totalSizeExceeded(let name, let projected, let limit):
            return String(
                format: String(localized: "Adding “%@” (%@ total) exceeds the %@ per-message limit."),
                name,
                CodexComposerAttachmentLimits.formatByteCount(projected),
                CodexComposerAttachmentLimits.formatByteCount(limit)
            )
        case .maxCountReached(let limit):
            return String(format: String(localized: "You can attach up to %lld items per message."), Int64(limit))
        }
    }
}

enum CodexComposerAttachmentLimits {
    static let maxCount = RemoteFileLimits.maxAttachmentsPerMessage
    static let maxUploadFileBytes = RemoteFileLimits.maxAttachmentUploadBytes
    static let maxMessageUploadTotalBytes = RemoteFileLimits.maxMessageAttachmentUploadTotalBytes

    static func validateUploadCandidate(
        filename: String,
        fileSize: UInt64,
        existingCount: Int,
        existingUploadedTotalBytes: UInt64
    ) -> CodexComposerAttachmentValidationError? {
        if existingCount >= maxCount {
            return .maxCountReached(limit: maxCount)
        }
        if fileSize == 0 {
            return .emptyFile(filename: filename)
        }
        if fileSize > maxUploadFileBytes {
            return .fileTooLarge(
                filename: filename,
                actualBytes: fileSize,
                limitBytes: maxUploadFileBytes
            )
        }
        let projected = existingUploadedTotalBytes.saturatingAdd(fileSize)
        if projected > maxMessageUploadTotalBytes {
            return .totalSizeExceeded(
                filename: filename,
                projectedTotalBytes: projected,
                limitBytes: maxMessageUploadTotalBytes
            )
        }
        return nil
    }

    static func formatByteCount(_ bytes: UInt64) -> String {
        let kb = 1024.0
        let mb = kb * 1024.0
        let gb = mb * 1024.0
        let val = Double(bytes)
        if val >= gb {
            return String(format: "%.1f GB", val / gb)
        }
        if val >= mb {
            return val >= 10 * mb
                ? String(format: "%.0f MB", val / mb)
                : String(format: "%.1f MB", val / mb)
        }
        if val >= kb {
            return String(format: "%.0f KB", val / kb)
        }
        return "\(bytes) B"
    }

    static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

private extension UInt64 {
    func saturatingAdd(_ other: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? .max : sum
    }
}

struct CodexMobileComposerAttachment: Identifiable, Equatable {
    let id: UUID
    var attachment: RemoteAgentAttachment
    var previewImage: UIImage?
    var annotationPrompt: String?
    var localFileURL: URL?
    var videoDurationSeconds: Double?
    var transferState: CodexAttachmentTransferState

    init(
        id: UUID = UUID(),
        attachment: RemoteAgentAttachment,
        previewImage: UIImage? = nil,
        annotationPrompt: String? = nil,
        localFileURL: URL? = nil,
        videoDurationSeconds: Double? = nil,
        transferState: CodexAttachmentTransferState = .ready
    ) {
        self.id = id
        self.attachment = attachment
        self.previewImage = previewImage
        self.annotationPrompt = annotationPrompt
        self.localFileURL = localFileURL
        self.videoDurationSeconds = videoDurationSeconds
        self.transferState = transferState
    }

    var kind: RemoteAttachmentKind { attachment.kind }
    var isImage: Bool { attachment.kind == .image }
    var isVideo: Bool { attachment.kind == .video }
    var isFile: Bool { attachment.kind == .file }
    var isAnnotated: Bool { annotationPrompt != nil }
    var filename: String { attachment.filename }
    var fileSizeBytes: UInt64 { attachment.fileSizeBytes }

    var fileKind: RemoteFileKind {
        RemoteFileKind.classify(name: filename, isDir: false, mimeType: attachment.mediaType)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
            && lhs.attachment == rhs.attachment
            && lhs.annotationPrompt == rhs.annotationPrompt
            && lhs.localFileURL == rhs.localFileURL
            && lhs.videoDurationSeconds == rhs.videoDurationSeconds
            && lhs.transferState == rhs.transferState
    }
}

// MARK: - Inline Trigger Parser (@ Bots & Files, / Slash Commands, $ Skills)

enum CodexMobileTrigger: Equatable, Sendable {
    case fileMention(range: NSRange, query: String)
    case slashCommand(range: NSRange, query: String)
    case skillMention(range: NSRange, query: String)

    var range: NSRange {
        switch self {
        case .fileMention(let r, _), .slashCommand(let r, _), .skillMention(let r, _):
            return r
        }
    }

    var query: String {
        switch self {
        case .fileMention(_, let q), .slashCommand(_, let q), .skillMention(_, let q):
            return q
        }
    }
}

enum CodexMobileTriggerParser {
    static func detect(
        in text: String,
        caretUTF16: Int,
        skillPrefix: String?
    ) -> CodexMobileTrigger? {
        let nsText = text as NSString
        let clampedCaret = min(max(0, caretUTF16), nsText.length)
        guard clampedCaret > 0 else { return nil }

        var tokenStart = clampedCaret
        while tokenStart > 0 {
            let scalar = nsText.character(at: tokenStart - 1)
            if scalar == 0x20 || scalar == 0x09 || scalar == 0x0A || scalar == 0x0D {
                break
            }
            tokenStart -= 1
        }

        let tokenLen = clampedCaret - tokenStart
        guard tokenLen >= 1 else { return nil }

        let firstChar = nsText.character(at: tokenStart)
        let tokenRange = NSRange(location: tokenStart, length: tokenLen)
        let queryRange = NSRange(location: tokenStart + 1, length: tokenLen - 1)
        let query = nsText.substring(with: queryRange)

        switch firstChar {
        case 0x40: // '@'
            if query.contains("\"") { return nil }
            return .fileMention(range: tokenRange, query: query)
        case 0x2F: // '/'
            if query.contains("/") { return nil }
            return .slashCommand(range: tokenRange, query: query)
        case 0x24: // '$'
            guard skillPrefix == "$" else { return nil }
            if query.contains("/") { return nil }
            return .skillMention(range: tokenRange, query: query)
        default:
            return nil
        }
    }

    static func replacing(
        trigger: CodexMobileTrigger,
        in text: String,
        with insertion: String
    ) -> (text: String, caretUTF16: Int) {
        let nsText = text as NSString
        guard trigger.range.location >= 0,
              trigger.range.location + trigger.range.length <= nsText.length else {
            return (text, nsText.length)
        }
        let updated = nsText.replacingCharacters(in: trigger.range, with: insertion)
        let nextCaret = trigger.range.location + (insertion as NSString).length
        return (updated, nextCaret)
    }
}

struct CodexMobileBotMention: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let handle: String
    let title: String
    let subtitle: String?

    init(id: String, handle: String, title: String, subtitle: String? = nil) {
        self.id = id
        let trimmedHandle = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        self.handle = trimmedHandle.isEmpty ? id : trimmedHandle
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = trimmedTitle.isEmpty ? self.handle : trimmedTitle
        let trimmedSubtitle = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.subtitle = (trimmedSubtitle?.isEmpty == false) ? trimmedSubtitle : nil
    }

    init(profile: RemoteBotProfile) {
        let trimmedName = profile.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let handle = trimmedName.isEmpty ? profile.id : trimmedName
        let trimmedTitle = profile.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedDesc = profile.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let subtitle: String?
        if !trimmedTitle.isEmpty && trimmedTitle.caseInsensitiveCompare(handle) != .orderedSame {
            subtitle = trimmedDesc.isEmpty ? trimmedTitle : "\(trimmedTitle) · \(trimmedDesc)"
        } else {
            subtitle = trimmedDesc.isEmpty ? nil : trimmedDesc
        }
        self.init(
            id: profile.id,
            handle: handle,
            title: trimmedTitle.isEmpty ? handle : trimmedTitle,
            subtitle: subtitle
        )
    }

    static func fromProfiles(_ profiles: [RemoteBotProfile]) -> [CodexMobileBotMention] {
        var seen = Set<String>()
        var result: [CodexMobileBotMention] = []
        for profile in profiles where profile.enabled {
            let mention = CodexMobileBotMention(profile: profile)
            guard seen.insert(mention.id.lowercased()).inserted else { continue }
            result.append(mention)
        }
        return result
    }

    static func search(
        query: String,
        in bots: [CodexMobileBotMention],
        limit: Int = 8
    ) -> [CodexMobileBotMention] {
        guard !bots.isEmpty, limit > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty {
            return Array(bots.prefix(limit))
        }
        var scored: [(score: Int, order: Int, bot: CodexMobileBotMention)] = []
        for (idx, bot) in bots.enumerated() {
            let candidates = [bot.handle, bot.id, bot.title]
            var bestScore: Int?
            for candidate in candidates {
                if let score = CodexMobileAgentCapabilities.matchScore(
                    query: trimmed,
                    name: candidate,
                    description: bot.subtitle ?? ""
                ) {
                    if let current = bestScore {
                        bestScore = max(current, score)
                    } else {
                        bestScore = score
                    }
                }
            }
            if let bestScore {
                scored.append((score: bestScore, order: idx, bot: bot))
            }
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.order < rhs.order
        }
        return Array(scored.prefix(limit).map(\.bot))
    }
}

struct CodexMobileCompletionItem: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case bot(id: String, handle: String)
        case file(relativePath: String)
        case slashCommand(name: String, insertsSpace: Bool)
        case skill(name: String, prefix: String)
    }

    let id: String
    let title: String
    let subtitle: String?
    let iconName: String
    let kind: Kind

    var isBot: Bool {
        if case .bot = kind { return true }
        return false
    }

    var isFile: Bool {
        if case .file = kind { return true }
        return false
    }

    var insertionText: String {
        switch kind {
        case .bot(_, let handle):
            let formatted = handle.contains(" ") ? "@\"\(handle)\"" : "@\(handle)"
            return "\(formatted) "
        case .file(let path):
            let formatted = path.contains(" ") ? "@\"\(path)\"" : "@\(path)"
            return "\(formatted) "
        case .slashCommand(let name, let insertsSpace):
            return insertsSpace ? "/\(name) " : "/\(name)"
        case .skill(let name, let prefix):
            return "\(prefix)\(name) "
        }
    }
}

enum CodexMobileMentionCompletionBuilder {
    static func build(
        query: String,
        availableBots: [CodexMobileBotMention],
        workspaceFiles: [String],
        botLimit: Int = 8,
        fileLimit: Int = 8
    ) -> (header: String, items: [CodexMobileCompletionItem]) {
        let matchedBots = CodexMobileBotMention.search(
            query: query,
            in: availableBots,
            limit: botLimit
        )
        let botItems = matchedBots.map { bot in
            CodexMobileCompletionItem(
                id: "bot::\(bot.id)",
                title: "@\(bot.handle)",
                subtitle: bot.subtitle,
                iconName: BotVisualStyle.symbolName(for: bot.id) ?? "sparkles",
                kind: .bot(id: bot.id, handle: bot.handle)
            )
        }

        let matchedFiles = CodexMobileWorkspaceFileCache.search(
            query: query,
            in: workspaceFiles,
            limit: fileLimit
        )
        let fileItems = matchedFiles.map { name in
            CodexMobileCompletionItem(
                id: "file::\(name)",
                title: name,
                subtitle: nil,
                iconName: name.hasSuffix("/") ? "folder" : "doc.text",
                kind: .file(relativePath: name)
            )
        }

        let hasBots = !botItems.isEmpty
        let hasFiles = !fileItems.isEmpty
        let header: String
        if hasBots && hasFiles {
            header = String(localized: "Bots & Files")
        } else if hasBots {
            header = String(localized: "Bots")
        } else {
            header = String(localized: "Workspace Files")
        }
        return (header, botItems + fileItems)
    }
}

// MARK: - Live Agent Composer Capabilities (Model / Effort / Mode / Slash Commands)

enum CodexMobileEffortOption: String, CaseIterable, Identifiable, Sendable {
    case low
    case medium
    case high
    case xhigh
    case max

    var id: String { rawValue }

    init?(rawConfigValue: String?) {
        guard let rawConfigValue else { return nil }
        switch rawConfigValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "low": self = .low
        case "medium", "med": self = .medium
        case "high": self = .high
        case "xhigh", "extra_high", "extra-high": self = .xhigh
        case "max": self = .max
        default: return nil
        }
    }

    var localizedTitle: String {
        switch self {
        case .low: return String(localized: "Low")
        case .medium: return String(localized: "Medium")
        case .high: return String(localized: "High")
        case .xhigh: return String(localized: "XHigh")
        case .max: return String(localized: "Max")
        }
    }
}

enum CodexMobilePermissionMode: String, CaseIterable, Identifiable, Sendable {
    case defaultMode
    case acceptEdits
    case plan
    case fullAccess
    case readOnly

    var id: String { rawValue }

    init?(rawModeValue: String?) {
        guard let rawModeValue else { return nil }
        switch rawModeValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "default", "ask", "normal", "on-request", "workspace-write", "dontask":
            self = .defaultMode
        case "acceptedits", "accept_edits", "accept-edits", "auto", "autoedit":
            self = .acceptEdits
        case "plan", "planmode", "plan_mode", "plan-mode":
            self = .plan
        case "bypasspermissions", "bypass_permissions", "bypass-permissions",
             "fullaccess", "full_access", "full-access", "danger-full-access", "never":
            self = .fullAccess
        case "readonly", "read_only", "read-only":
            self = .readOnly
        default:
            return nil
        }
    }

    var localizedTitle: String {
        switch self {
        case .defaultMode: return String(localized: "Default")
        case .acceptEdits: return String(localized: "Accept edits")
        case .plan: return String(localized: "Plan")
        case .fullAccess: return String(localized: "Full access")
        case .readOnly: return String(localized: "Read only")
        }
    }

    var iconName: String {
        switch self {
        case .defaultMode: return "shield"
        case .acceptEdits: return "checkmark.shield"
        case .plan: return "map"
        case .fullAccess: return "exclamationmark.shield"
        case .readOnly: return "eye"
        }
    }

    var isWarning: Bool { self == .fullAccess }
}

struct CodexMobileAgentCapabilities: Equatable, Sendable {
    let supportsModelSwitch: Bool
    let effortOptions: [CodexMobileEffortOption]
    let usesDirectEffortCommand: Bool
    let modes: [CodexMobilePermissionMode]
    let skillPrefix: String?
    let supportsNativeSteer: Bool

    static func forAgent(_ rawSource: String) -> Self {
        switch rawSource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude", "claude-code":
            return Self(
                supportsModelSwitch: true,
                effortOptions: [.low, .medium, .high, .xhigh, .max],
                usesDirectEffortCommand: true,
                modes: [.defaultMode, .acceptEdits, .plan, .fullAccess],
                skillPrefix: "/",
                supportsNativeSteer: false
            )
        case "codex":
            return Self(
                supportsModelSwitch: true,
                effortOptions: [.low, .medium, .high, .xhigh],
                usesDirectEffortCommand: false,
                modes: [.defaultMode, .plan, .fullAccess, .readOnly],
                skillPrefix: "$",
                supportsNativeSteer: true
            )
        case "traecli", "traex", "trae":
            return Self(
                supportsModelSwitch: true,
                effortOptions: [.low, .medium, .high, .xhigh],
                usesDirectEffortCommand: false,
                modes: [.defaultMode, .acceptEdits, .plan, .fullAccess, .readOnly],
                skillPrefix: "/",
                supportsNativeSteer: true
            )
        case "agy", "antigravity", "google-antigravity", "antigravity-cli", "googleantigravity":
            return Self(
                supportsModelSwitch: true,
                effortOptions: [.low, .medium, .high, .xhigh],
                usesDirectEffortCommand: true,
                modes: [.defaultMode, .acceptEdits, .plan],
                skillPrefix: "/",
                supportsNativeSteer: true
            )
        case "cursor", "cursor-cli", "cursor-agent":
            return Self(
                supportsModelSwitch: true,
                effortOptions: [],
                usesDirectEffortCommand: false,
                modes: [],
                skillPrefix: "/",
                supportsNativeSteer: false
            )
        default:
            return Self(
                supportsModelSwitch: false,
                effortOptions: [],
                usesDirectEffortCommand: false,
                modes: [],
                skillPrefix: "/",
                supportsNativeSteer: false
            )
        }
    }

    /// Returns per-model reasoning effort levels when a model explicitly declares
    /// or restricts its supported levels (for example Antigravity's Carbon/Orchestrator
    /// presets), or `nil` when all agent-level efforts apply.
    static func modelSupportedEfforts(
        agentSource: String,
        modelID: String?,
        catalogModel: RemoteAgentCatalogModel? = nil
    ) -> [CodexMobileEffortOption]? {
        if let rawSupported = catalogModel?.supported_efforts {
            return rawSupported.compactMap { CodexMobileEffortOption(rawConfigValue: $0) }
        }
        let normalizedSource = agentSource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedModel = (modelID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedModel.isEmpty else { return nil }

        switch normalizedSource {
        case "agy", "antigravity", "google-antigravity", "antigravity-cli", "googleantigravity":
            if normalizedModel.contains("orchestrator") {
                return []
            }
            if normalizedModel.hasPrefix("gemini-4-carbon")
                || normalizedModel.hasPrefix("gemini carbon")
                || normalizedModel.hasPrefix("gemini 4 carbon")
                || normalizedModel.hasPrefix("claude-opus-5-5")
                || normalizedModel.hasPrefix("claude opus 5.5")
                || normalizedModel.hasPrefix("claude-sonnet-5-5")
                || normalizedModel.hasPrefix("claude sonnet 5.5") {
                return [.low, .medium, .high]
            }
            if normalizedModel.hasPrefix("gemini-4-neon")
                || normalizedModel.hasPrefix("gemini neon")
                || normalizedModel.hasPrefix("gemini 4 neon")
                || normalizedModel.hasPrefix("gemini-helium")
                || normalizedModel.hasPrefix("gemini helium")
                || normalizedModel.hasPrefix("gemini-4-hydrogen")
                || normalizedModel.hasPrefix("gemini hydrogen")
                || normalizedModel.hasPrefix("gemini 4 hydrogen") {
                return [.low, .medium, .high, .xhigh]
            }
            return nil
        default:
            return nil
        }
    }

    /// Effort levels available for live runtime switching in an active session,
    /// refined by the active model's declared capabilities.
    func liveEffortOptions(
        agentSource: String,
        modelID: String?,
        catalogModel: RemoteAgentCatalogModel? = nil
    ) -> [CodexMobileEffortOption] {
        guard !effortOptions.isEmpty else { return [] }
        guard let modelLimits = Self.modelSupportedEfforts(
            agentSource: agentSource,
            modelID: modelID,
            catalogModel: catalogModel
        ) else {
            return effortOptions
        }
        let allowed = Set(modelLimits)
        return effortOptions.filter { allowed.contains($0) }
    }

    /// Effort levels supported when launching or resuming an Agent via `agents.action(launch)`.
    /// Mirrors `ALAgent.supportedReasoningEfforts` and `VisualAgentCreationView.availableEffortOptions`.
    static func launchEffortOptions(
        for rawAgentID: String,
        modelID: String?,
        catalogModel: RemoteAgentCatalogModel? = nil
    ) -> [CodexMobileEffortOption] {
        let normalized = rawAgentID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedModel = (modelID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let baseOptions: [CodexMobileEffortOption]
        switch normalized {
        case "claude", "claude-code":
            baseOptions = [.low, .medium, .high, .xhigh, .max]
        case "agy", "antigravity", "google-antigravity", "antigravity-cli", "googleantigravity":
            baseOptions = [.low, .medium, .high, .xhigh]
        case "codex", "traecli", "traex", "trae":
            baseOptions = [.low, .medium, .high, .xhigh]
        case "cursor", "cursor-cli", "cursor-agent":
            // Cursor encodes effort in `--model <model>[effort=<level>]`, so an
            // explicit non-default model must be chosen first.
            guard !trimmedModel.isEmpty else { return [] }
            baseOptions = [.low, .medium, .high, .xhigh]
        default:
            return []
        }

        guard let modelLimits = modelSupportedEfforts(
            agentSource: normalized,
            modelID: trimmedModel,
            catalogModel: catalogModel
        ) else {
            return baseOptions
        }
        let allowed = Set(modelLimits)
        return baseOptions.filter { allowed.contains($0) }
    }

    func modelSwitchCommand(modelID: String, effort: CodexMobileEffortOption? = nil) -> String {
        if let effort, !usesDirectEffortCommand, !effortOptions.isEmpty {
            return "/model \(modelID) --reasoning=\(effort.rawValue)"
        }
        return "/model \(modelID)"
    }

    func effortSwitchCommand(effort: CodexMobileEffortOption, activeModelID: String?) -> String? {
        if usesDirectEffortCommand {
            return "/effort \(effort.rawValue)"
        }
        guard let model = activeModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !model.isEmpty else {
            return nil
        }
        return "/model \(model) --reasoning=\(effort.rawValue)"
    }

    func modeSwitchCommand(mode: CodexMobilePermissionMode, agentSource: String) -> String? {
        if mode == .plan { return "/plan" }
        let normalized = agentSource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "traecli" || normalized == "traex" {
            switch mode {
            case .defaultMode: return "/permissions default"
            case .acceptEdits: return "/permissions auto"
            case .fullAccess: return "/permissions full-access"
            case .readOnly: return "/permissions read-only"
            case .plan: return "/plan"
            }
        }
        return "/permissions"
    }

    /// Resolves built-in slash commands for `agentSource`, preferring the canonical
    /// list pushed by `AdeckDaemon` via `catalog.agents[].slash_commands` and
    /// falling back to `defaultSlashCommands(for:)` only for older hosts.
    static func slashCommands(
        for agentSource: String?,
        catalog: RemoteAgentCatalog?
    ) -> [AgentSlashCommandOption] {
        if let catalog,
           let source = agentSource?.trimmingCharacters(in: .whitespacesAndNewlines),
           !source.isEmpty {
            let canonical = RemoteAgent.canonicalCatalogAgentID(for: source, in: catalog) ?? source
            if let matched = catalog.agents.first(where: {
                $0.id.caseInsensitiveCompare(canonical) == .orderedSame
                    || $0.id.caseInsensitiveCompare(source) == .orderedSame
            }), let remote = matched.slash_commands, !remote.isEmpty {
                return remote.map {
                    AgentSlashCommandOption(
                        name: $0.name,
                        description: $0.description,
                        insertsSpace: $0.inserts_space ?? true
                    )
                }
            }
        }
        return defaultSlashCommands(for: agentSource)
    }

    static func defaultSlashCommands(for agentSource: String?) -> [AgentSlashCommandOption] {
        let normalized = (agentSource ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "agy", "google-antigravity", "antigravity-cli", "googleantigravity":
            return [
                AgentSlashCommandOption(
                    name: "plan",
                    description: String(localized: "Enter planning mode."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "grill-me",
                    description: String(localized: "Interview you to align on a plan before starting."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "goal",
                    description: String(localized: "Run autonomously until the goal is verified complete."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "model",
                    description: String(localized: "Switch active model."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "effort",
                    description: String(localized: "Set reasoning effort (low/medium/high/xhigh/max)."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "compact",
                    description: String(localized: "Compact conversation context."),
                    insertsSpace: false
                ),
                AgentSlashCommandOption(
                    name: "clear",
                    description: String(localized: "Start a fresh conversation."),
                    insertsSpace: false
                ),
                AgentSlashCommandOption(
                    name: "usage",
                    description: String(localized: "Show model quota usage."),
                    insertsSpace: false
                ),
                AgentSlashCommandOption(
                    name: "context",
                    description: String(localized: "Show context usage breakdown."),
                    insertsSpace: false
                ),
                AgentSlashCommandOption(
                    name: "boost",
                    description: String(localized: "Run multi-agent deep reasoning loop."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "teamwork",
                    description: String(localized: "Launch collaborative multi-agent team."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "swarm",
                    description: String(localized: "Run a swarm of workers on a shared board."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "browser",
                    description: String(localized: "Delegate web browsing or UI checks to browser agent."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "schedule",
                    description: String(localized: "Set a one-shot timer or recurring schedule."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "learn",
                    description: String(localized: "Capture session lessons as persistent rules or skills."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "btw",
                    description: String(localized: "Ask a side question without interrupting the turn."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "fork",
                    description: String(localized: "Branch the current conversation into a new session."),
                    insertsSpace: false
                ),
                AgentSlashCommandOption(
                    name: "rewind",
                    description: String(localized: "Roll back conversation history to a previous message."),
                    insertsSpace: false
                ),
                AgentSlashCommandOption(
                    name: "diff",
                    description: String(localized: "Show Git diff summary."),
                    insertsSpace: false
                ),
                AgentSlashCommandOption(
                    name: "permissions",
                    description: String(localized: "Configure tool permissions."),
                    insertsSpace: false
                ),
                AgentSlashCommandOption(
                    name: "artifact",
                    description: String(localized: "Open the Artifact Review panel."),
                    insertsSpace: false
                ),
                AgentSlashCommandOption(
                    name: "help",
                    description: String(localized: "Show commands and keyboard shortcuts."),
                    insertsSpace: false
                ),
            ]
        default:
            return [
                AgentSlashCommandOption(
                    name: "plan",
                    description: String(localized: "Enter planning mode."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "model",
                    description: String(localized: "Switch active model."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "compact",
                    description: String(localized: "Compact conversation context."),
                    insertsSpace: false
                ),
                AgentSlashCommandOption(
                    name: "review",
                    description: String(localized: "Review current code changes."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "goal",
                    description: String(localized: "Set or update the current goal."),
                    insertsSpace: true
                ),
                AgentSlashCommandOption(
                    name: "loop",
                    description: String(localized: "Run a prompt repeatedly on an interval."),
                    insertsSpace: true
                ),
            ]
        }
    }

    static func matchScore(query: String, name: String, description: String) -> Int? {
        let lowerQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerQuery.isEmpty { return 0 }
        let lowerName = name.lowercased()
        if lowerName == lowerQuery {
            return 1_000
        }
        if lowerName.hasPrefix(lowerQuery) {
            return 800 - min(lowerName.count, 100)
        }
        if lowerName.contains(lowerQuery) {
            return 600 - min(lowerName.count, 100)
        }
        if let fuzzy = fuzzyNameScore(query: lowerQuery, target: lowerName) {
            return 400 + fuzzy
        }
        if description.lowercased().contains(lowerQuery) {
            return 200
        }
        return nil
    }

    private static func fuzzyNameScore(query: String, target: String) -> Int? {
        var qIdx = query.startIndex
        var score = 0
        var prevMatched = false
        var prevChar: Character?

        for ch in target {
            if qIdx < query.endIndex, ch == query[qIdx] {
                if prevMatched {
                    score += 8
                } else if prevChar == nil || prevChar == "-" || prevChar == "_" {
                    score += 6
                } else {
                    score += 2
                }
                qIdx = query.index(after: qIdx)
                prevMatched = true
            } else {
                prevMatched = false
            }
            prevChar = ch
        }
        return qIdx == query.endIndex ? score : nil
    }
}

// MARK: - Follow-Up Queue While Running & Prompt History

struct CodexMobileQueuedFollowUp: Identifiable, Equatable {
    let id: UUID
    let text: String
    let attachments: [CodexMobileComposerAttachment]
    let skillName: String?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        text: String,
        attachments: [CodexMobileComposerAttachment] = [],
        skillName: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.skillName = skillName
        self.createdAt = createdAt
    }

    var previewLine: String {
        let first = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map(String.init) ?? ""
        if !first.isEmpty { return first }
        if !attachments.isEmpty {
            return String(
                format: String(localized: "%lld image(s)"),
                Int64(attachments.count)
            )
        }
        return ""
    }
}

struct CodexMobileHistoryNavigator: Equatable {
    private(set) var index: Int? = nil
    private(set) var stashedDraft: String = ""

    var isBrowsing: Bool { index != nil }

    mutating func reset() {
        index = nil
        stashedDraft = ""
    }

    mutating func stepBackward(currentDraft: String, history: [String]) -> String? {
        guard !history.isEmpty else { return nil }
        if let current = index {
            guard current > 0 else { return nil }
            index = current - 1
            return history[current - 1]
        } else {
            stashedDraft = currentDraft
            index = history.count - 1
            return history[history.count - 1]
        }
    }

    mutating func stepForward(history: [String]) -> String? {
        guard let current = index else { return nil }
        let next = current + 1
        if next < history.count {
            index = next
            return history[next]
        } else {
            let restored = stashedDraft
            reset()
            return restored
        }
    }
}

@MainActor
final class CodexMobileFollowUpStore: ObservableObject {
    static let shared = CodexMobileFollowUpStore()

    static let maxQueuedPerSession = 16
    static let maxHistoryPerSession = 50
    static let maxTrackedSessions = 48

    struct SessionBucket {
        var queued: [CodexMobileQueuedFollowUp] = []
        var history: [String] = []
        var lastTouched: Date = Date()
    }

    @Published private var buckets: [String: SessionBucket] = [:]

    private init() {}

    static func key(deviceID: String, sessionID: String) -> String {
        "\(deviceID)::\(sessionID)"
    }

    func queuedItems(deviceID: String, sessionID: String) -> [CodexMobileQueuedFollowUp] {
        buckets[Self.key(deviceID: deviceID, sessionID: sessionID)]?.queued ?? []
    }

    func hasQueuedItems(deviceID: String, sessionID: String) -> Bool {
        !(buckets[Self.key(deviceID: deviceID, sessionID: sessionID)]?.queued.isEmpty ?? true)
    }

    var queuedSessionKeys: Set<String> {
        Set(buckets.compactMap { $0.value.queued.isEmpty ? nil : $0.key })
    }

    func history(deviceID: String, sessionID: String) -> [String] {
        buckets[Self.key(deviceID: deviceID, sessionID: sessionID)]?.history ?? []
    }

    @discardableResult
    func enqueue(
        text: String,
        attachments: [CodexMobileComposerAttachment],
        skillName: String?,
        deviceID: String,
        sessionID: String
    ) -> CodexMobileQueuedFollowUp? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return nil }
        let key = Self.key(deviceID: deviceID, sessionID: sessionID)
        var bucket = buckets[key] ?? SessionBucket()
        guard bucket.queued.count < Self.maxQueuedPerSession else { return nil }
        let item = CodexMobileQueuedFollowUp(
            text: trimmed,
            attachments: attachments,
            skillName: skillName
        )
        bucket.queued.append(item)
        bucket.lastTouched = Date()
        buckets[key] = bucket
        evictIfNeeded(keeping: key)
        return item
    }

    func requeueFront(
        _ item: CodexMobileQueuedFollowUp,
        deviceID: String,
        sessionID: String
    ) {
        let key = Self.key(deviceID: deviceID, sessionID: sessionID)
        var bucket = buckets[key] ?? SessionBucket()
        guard !bucket.queued.contains(where: { $0.id == item.id }) else { return }
        bucket.queued.insert(item, at: 0)
        bucket.lastTouched = Date()
        buckets[key] = bucket
        evictIfNeeded(keeping: key)
    }

    func popNext(deviceID: String, sessionID: String) -> CodexMobileQueuedFollowUp? {
        let key = Self.key(deviceID: deviceID, sessionID: sessionID)
        guard var bucket = buckets[key], !bucket.queued.isEmpty else { return nil }
        let next = bucket.queued.removeFirst()
        bucket.lastTouched = Date()
        buckets[key] = bucket
        return next
    }

    func remove(id: UUID, deviceID: String, sessionID: String) -> CodexMobileQueuedFollowUp? {
        let key = Self.key(deviceID: deviceID, sessionID: sessionID)
        guard var bucket = buckets[key],
              let idx = bucket.queued.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = bucket.queued.remove(at: idx)
        bucket.lastTouched = Date()
        buckets[key] = bucket
        return removed
    }

    func recordHistory(_ text: String, deviceID: String, sessionID: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let key = Self.key(deviceID: deviceID, sessionID: sessionID)
        var bucket = buckets[key] ?? SessionBucket()
        if bucket.history.last != trimmed {
            bucket.history.append(trimmed)
            if bucket.history.count > Self.maxHistoryPerSession {
                bucket.history.removeFirst(bucket.history.count - Self.maxHistoryPerSession)
            }
        }
        bucket.lastTouched = Date()
        buckets[key] = bucket
        evictIfNeeded(keeping: key)
    }

    /// Moves queued follow-up messages and merges prompt history from a saved
    /// historical session key onto the newly launched live session key so
    /// back-to-back prompts entered while resuming deliver in strict FIFO order.
    func migrateSession(
        fromDeviceID: String,
        fromSessionID: String,
        toDeviceID: String,
        toSessionID: String
    ) {
        let fromKey = Self.key(deviceID: fromDeviceID, sessionID: fromSessionID)
        let toKey = Self.key(deviceID: toDeviceID, sessionID: toSessionID)
        guard fromKey != toKey, var source = buckets[fromKey] else { return }
        guard !source.queued.isEmpty || !source.history.isEmpty else { return }

        var destination = buckets[toKey] ?? SessionBucket()
        if !source.queued.isEmpty {
            let existingIDs = Set(destination.queued.map(\.id))
            let moved = source.queued.filter { !existingIDs.contains($0.id) }
            destination.queued = Array((moved + destination.queued).prefix(Self.maxQueuedPerSession))
            source.queued = []
        }
        if !source.history.isEmpty {
            var mergedHistory = destination.history
            for item in source.history where mergedHistory.last != item {
                mergedHistory.append(item)
            }
            if mergedHistory.count > Self.maxHistoryPerSession {
                mergedHistory.removeFirst(mergedHistory.count - Self.maxHistoryPerSession)
            }
            destination.history = mergedHistory
        }
        destination.lastTouched = Date()
        buckets[fromKey] = source
        buckets[toKey] = destination
        evictIfNeeded(keeping: toKey)
    }

    private func evictIfNeeded(keeping activeKey: String) {
        guard buckets.count > Self.maxTrackedSessions else { return }
        let removable = buckets
            .filter { $0.key != activeKey && $0.value.queued.isEmpty }
            .sorted { $0.value.lastTouched < $1.value.lastTouched }
        for (k, _) in removable {
            buckets.removeValue(forKey: k)
            if buckets.count <= Self.maxTrackedSessions { break }
        }
    }
}

/// Composer interaction mode for a thread detail view, distinguishing live
/// sessions from saved historical sessions that auto-resume on prompt submit.
enum SavedSessionComposerMode: Equatable, Sendable {
    case live
    case autoResumeOnPrompt(isResuming: Bool)
    case offlineHost(canResumeWhenOnline: Bool)
    case readOnlyUnsupported

    static func resolve(
        isDisconnected: Bool,
        isSocketOffline: Bool,
        isHostOnline: Bool,
        supportsRemoteResume: Bool,
        isResumingArchived: Bool
    ) -> SavedSessionComposerMode {
        guard isDisconnected else { return .live }
        if !isSocketOffline && isHostOnline && supportsRemoteResume {
            return .autoResumeOnPrompt(isResuming: isResumingArchived)
        }
        if supportsRemoteResume {
            return .offlineHost(canResumeWhenOnline: true)
        }
        return .readOnlyUnsupported
    }

    var isAutoResumeOnPrompt: Bool {
        if case .autoResumeOnPrompt = self { return true }
        return false
    }

    var isResumingArchivedSession: Bool {
        if case .autoResumeOnPrompt(let isResuming) = self { return isResuming }
        return false
    }

    /// True when composer controls should treat the session as offline/read-only.
    func isComposerOffline(isSocketOffline: Bool) -> Bool {
        switch self {
        case .live:
            return isSocketOffline
        case .autoResumeOnPrompt:
            return false
        case .offlineHost, .readOnlyUnsupported:
            return true
        }
    }

    /// True when the composer should accept Send/Submit for the current draft.
    func canSend(hasText: Bool, hasAttachments: Bool, isSocketOffline: Bool) -> Bool {
        switch self {
        case .live:
            return isSocketOffline ? hasText : (hasText || hasAttachments)
        case .autoResumeOnPrompt:
            return hasText || hasAttachments
        case .offlineHost, .readOnlyUnsupported:
            return false
        }
    }
}

/// Level-triggered per-session eligibility and cooldown state machine for
/// automatic queued follow-up delivery once an Agent is idle.
struct CodexMobileFollowUpFlushGate: Equatable, Sendable {
    enum FlushOutcome: Equatable, Sendable {
        case sent
        case busyRetry
        case failedOrOffline
    }

    struct SessionState: Equatable, Sendable {
        var inFlight = false
        var cooldownUntil: Date?
    }

    static let defaultSettleDelay: TimeInterval = 0.3
    static let postSendTurnStartCooldown: TimeInterval = 3.5
    static let busyRetryCooldown: TimeInterval = 1.5

    private(set) var states: [String: SessionState] = [:]

    mutating func observeAgentStatus(_ status: RemoteAgentStatus, for key: String) {
        guard status.isActive else { return }
        if var state = states[key], state.cooldownUntil != nil {
            state.cooldownUntil = nil
            states[key] = state
        }
    }

    mutating func beginFlush(for key: String) {
        var state = states[key] ?? SessionState()
        state.inFlight = true
        state.cooldownUntil = nil
        states[key] = state
    }

    mutating func completeFlush(
        for key: String,
        outcome: FlushOutcome,
        now: Date = Date()
    ) {
        var state = states[key] ?? SessionState()
        state.inFlight = false
        switch outcome {
        case .sent:
            state.cooldownUntil = now.addingTimeInterval(Self.postSendTurnStartCooldown)
        case .busyRetry:
            state.cooldownUntil = now.addingTimeInterval(Self.busyRetryCooldown)
        case .failedOrOffline:
            state.cooldownUntil = nil
        }
        states[key] = state
    }

    mutating func reset(for key: String) {
        states.removeValue(forKey: key)
    }

    mutating func resetAll() {
        states.removeAll()
    }

    func nextFlushDelay(
        for key: String,
        isConnected: Bool,
        agentStatus: RemoteAgentStatus,
        hasPendingLaunch: Bool,
        hasActivePrompts: Bool,
        hasQueuedItems: Bool,
        now: Date = Date()
    ) -> TimeInterval? {
        guard isConnected,
              agentStatus == .idle,
              !hasPendingLaunch,
              !hasActivePrompts,
              hasQueuedItems else {
            return nil
        }
        if let state = states[key] {
            if state.inFlight {
                return nil
            }
            if let cooldownUntil = state.cooldownUntil {
                let remaining = cooldownUntil.timeIntervalSince(now)
                return max(Self.defaultSettleDelay, remaining)
            }
        }
        return Self.defaultSettleDelay
    }
}

// MARK: - Remote Workspace File Cache for Inline @ Mentions

@MainActor
final class CodexMobileWorkspaceFileCache {
    static let shared = CodexMobileWorkspaceFileCache()

    private struct Entry {
        let files: [String]
        let fetchedAt: Date
    }

    private var entries: [String: Entry] = [:]
    private let ttl: TimeInterval = 45

    private init() {}

    func cachedFiles(deviceID: String, cwd: String) -> [String]? {
        let key = "\(deviceID)::\(cwd)"
        guard let entry = entries[key], Date().timeIntervalSince(entry.fetchedAt) < ttl else {
            return nil
        }
        return entry.files
    }

    func fetchFiles(api: RemoteAPI, deviceID: String, cwd: String) async -> [String] {
        if let cached = cachedFiles(deviceID: deviceID, cwd: cwd) {
            return cached
        }
        do {
            let listing = try await api.filesList(
                deviceID: deviceID,
                path: cwd,
                includeHidden: false,
                offset: 0,
                limit: 200
            )
            var names: [String] = []
            names.reserveCapacity(listing.entries.count)
            for item in listing.entries {
                names.append(item.is_dir ? "\(item.name)/" : item.name)
            }
            let key = "\(deviceID)::\(cwd)"
            entries[key] = Entry(files: names, fetchedAt: Date())
            return names
        } catch {
            return []
        }
    }

    nonisolated static func search(query: String, in files: [String], limit: Int = 8) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty { return Array(files.prefix(limit)) }
        let scored: [(Int, String)] = files.compactMap { path in
            let lower = path.lowercased()
            if lower == trimmed { return (1000, path) }
            if lower.hasPrefix(trimmed) { return (800 - path.count, path) }
            if lower.contains(trimmed) { return (500 - path.count, path) }
            return nil
        }
        return scored.sorted { $0.0 > $1.0 }.prefix(limit).map(\.1)
    }
}

// MARK: - Native Auto-Growing UITextView (IME-Safe, Image Paste, Hardware Keyboard)

/// Pure state machine bridging SwiftUI `@Binding var isFocused: Bool` with
/// UIKit `UITextView` first-responder transitions without fighting UIKit on
/// stale in-flight `updateUIView` renders or coalesced focus flips.
struct CodexComposerFocusSynchronizer: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case none
        case becomeFirstResponder
        case resignFirstResponder
    }

    private(set) var lastSyncedFocus: Bool = false
    private(set) var pendingUIKitFocus: Bool? = nil

    /// Called during `UIViewRepresentable.updateUIView` with the current SwiftUI
    /// binding value and whether the underlying `UITextView` is currently first responder.
    mutating func reconcileSwiftUIUpdate(
        wantFocus: Bool,
        isFirstResponder: Bool
    ) -> Action {
        if let pending = pendingUIKitFocus {
            if wantFocus == pending {
                pendingUIKitFocus = nil
                lastSyncedFocus = wantFocus
            }
            return .none
        }

        guard wantFocus != lastSyncedFocus else {
            return .none
        }

        lastSyncedFocus = wantFocus
        if wantFocus && !isFirstResponder {
            return .becomeFirstResponder
        }
        if !wantFocus && isFirstResponder {
            return .resignFirstResponder
        }
        return .none
    }

    /// Called from `textViewDidBeginEditing` (`focused = true`) or
    /// `textViewDidEndEditing` (`focused = false`). Returns `true` when SwiftUI's
    /// binding needs to be updated to `focused`.
    mutating func handleUIKitFocusChange(
        to focused: Bool,
        currentBindingValue: Bool
    ) -> Bool {
        if currentBindingValue == focused {
            pendingUIKitFocus = nil
            lastSyncedFocus = focused
            return false
        }
        pendingUIKitFocus = focused
        return true
    }

    /// Settles a UIKit-initiated focus change on the next main-queue turn in case
    /// SwiftUI coalesced a rapid `true -> false -> true` flip without invoking
    /// `updateUIView`, or SwiftUI programmatically flipped `isFocused` in the same
    /// frame after accepting the write.
    mutating func settlePendingUIKitFocus(
        expectedPending: Bool,
        currentBindingValue: Bool,
        bindingAcceptedWrite: Bool,
        isFirstResponder: Bool
    ) -> Action {
        guard pendingUIKitFocus == expectedPending else { return .none }
        pendingUIKitFocus = nil
        lastSyncedFocus = currentBindingValue
        guard bindingAcceptedWrite else { return .none }
        if currentBindingValue && !isFirstResponder {
            return .becomeFirstResponder
        }
        if !currentBindingValue && isFirstResponder {
            return .resignFirstResponder
        }
        return .none
    }

    /// Resets focus tracking if an asynchronous `becomeFirstResponder()` call fails
    /// (for example when the text view is not yet in a window).
    mutating func handleBecomeFirstResponderFailed() {
        pendingUIKitFocus = nil
        lastSyncedFocus = false
    }
}

struct CodexGrowingTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    @Binding var caretUTF16: Int
    @Binding var requestedCaretUTF16: Int?
    @Binding var isFocused: Bool
    let placeholder: String
    var isEditable: Bool = true
    let isCompletionActive: Bool
    let onSubmit: (Bool) -> Void
    let onCompletionAccept: () -> Void
    let onCompletionDismiss: () -> Void
    let onHistoryUp: () -> Bool
    let onHistoryDown: () -> Bool
    let onPasteImage: (UIImage) -> Void

    private static let minHeight: CGFloat = 34
    private static let maxHeight: CGFloat = 136

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> ComposerUITextView {
        let tv = ComposerUITextView()
        tv.delegate = context.coordinator
        tv.coordinator = context.coordinator
        tv.backgroundColor = .clear
        tv.font = UIFont.systemFont(ofSize: 15)
        tv.textColor = UIColor(Theme.textPrimary)
        tv.tintColor = UIColor(Theme.accent)
        tv.textContainerInset = UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        tv.textContainer.lineFragmentPadding = 4
        tv.isEditable = isEditable
        tv.isScrollEnabled = false
        tv.alwaysBounceVertical = false
        tv.showsVerticalScrollIndicator = true
        tv.keyboardDismissMode = .interactive
        tv.autocorrectionType = .default
        tv.autocapitalizationType = .sentences
        tv.returnKeyType = .default
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.text = text
        tv.placeholderLabel.text = placeholder
        tv.placeholderLabel.isHidden = !text.isEmpty
        context.coordinator.textView = tv
        context.coordinator.lastSyncedText = text
        context.coordinator.lastSyncedPlaceholder = placeholder
        context.coordinator.lastSyncedIsEditable = isEditable
        context.coordinator.recalculateHeight()
        return tv
    }

    func updateUIView(_ tv: ComposerUITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.isUpdatingUIView = true
        defer { coordinator.isUpdatingUIView = false }

        coordinator.parent = self
        tv.coordinator = coordinator
        if coordinator.lastSyncedIsEditable != isEditable {
            coordinator.lastSyncedIsEditable = isEditable
            tv.isEditable = isEditable
        }
        if coordinator.lastSyncedPlaceholder != placeholder {
            coordinator.lastSyncedPlaceholder = placeholder
            tv.placeholderLabel.text = placeholder
        }

        if coordinator.lastSyncedText != text && tv.markedTextRange == nil {
            coordinator.lastSyncedText = text
            if tv.text != text {
                tv.text = text
                coordinator.recalculateHeight()
            }
        }
        let shouldHidePlaceholder = !(tv.text ?? "").isEmpty
        if tv.placeholderLabel.isHidden != shouldHidePlaceholder {
            tv.placeholderLabel.isHidden = shouldHidePlaceholder
        }

        if let requested = requestedCaretUTF16 {
            let clamped = min(max(0, requested), (tv.text as NSString).length)
            tv.selectedRange = NSRange(location: clamped, length: 0)
            coordinator.lastReportedCaret = clamped
            DispatchQueue.main.async {
                self.requestedCaretUTF16 = nil
            }
        }

        let focusAction = coordinator.focusSync.reconcileSwiftUIUpdate(
            wantFocus: isFocused,
            isFirstResponder: tv.isFirstResponder
        )
        coordinator.applyFocusAction(focusAction)
    }

    final class ComposerUITextView: UITextView {
        weak var coordinator: Coordinator?

        let placeholderLabel: UILabel = {
            let label = UILabel()
            label.font = UIFont.systemFont(ofSize: 15)
            label.textColor = UIColor(Theme.textTertiary)
            label.numberOfLines = 1
            label.translatesAutoresizingMaskIntoConstraints = false
            return label
        }()

        override init(frame: CGRect, textContainer: NSTextContainer?) {
            super.init(frame: frame, textContainer: textContainer)
            addSubview(placeholderLabel)
            NSLayoutConstraint.activate([
                placeholderLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
                placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
                placeholderLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)), UIPasteboard.general.hasImages {
                return true
            }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            let pb = UIPasteboard.general
            if pb.hasImages, let image = pb.image {
                let raw = pb.string ?? ""
                let ignored = CharacterSet.whitespacesAndNewlines
                    .union(CharacterSet(charactersIn: "\u{FFFC}\u{FEFF}\u{200B}\u{200C}\u{200D}"))
                let cleaned = raw.trimmingCharacters(in: ignored)
                let lower = cleaned.lowercased()
                let isImageCompanion = cleaned.isEmpty
                    || (!cleaned.contains("\n") && (
                        lower == "[image]" || lower == "[图片]" || lower.hasPrefix("<img")
                        || ((lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("data:image/"))
                            && !cleaned.contains(where: \.isWhitespace))
                        || ["png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "tiff", "tif", "bmp"]
                            .contains((cleaned as NSString).pathExtension.lowercased())
                    ))
                if isImageCompanion {
                    coordinator?.parent.onPasteImage(image)
                    return
                }
            }
            super.paste(sender)
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            guard markedTextRange == nil else {
                super.pressesBegan(presses, with: event)
                return
            }
            for press in presses {
                guard let key = press.key else { continue }
                let mods = key.modifierFlags.intersection([.command, .shift, .alternate, .control])
                let isCompletion = coordinator?.parent.isCompletionActive == true

                if key.keyCode == .keyboardEscape, isCompletion, mods.isEmpty {
                    coordinator?.parent.onCompletionDismiss()
                    return
                }
                if key.keyCode == .keyboardTab, isCompletion, mods.isEmpty {
                    coordinator?.parent.onCompletionAccept()
                    return
                }
                if key.keyCode == .keyboardReturnOrEnter || key.keyCode == .keypadEnter {
                    if mods == [.command] {
                        coordinator?.parent.onSubmit(true)
                        return
                    }
                    if mods.isEmpty {
                        if isCompletion {
                            coordinator?.parent.onCompletionAccept()
                        } else {
                            coordinator?.parent.onSubmit(false)
                        }
                        return
                    }
                    if mods == [.shift] || mods == [.alternate] {
                        insertText("\n")
                        return
                    }
                }
                if !isCompletion, mods.isEmpty {
                    if key.keyCode == .keyboardUpArrow, isCaretOnFirstLine() {
                        if coordinator?.parent.onHistoryUp() == true { return }
                    } else if key.keyCode == .keyboardDownArrow, isCaretOnLastLine() {
                        if coordinator?.parent.onHistoryDown() == true { return }
                    }
                }
            }
            super.pressesBegan(presses, with: event)
        }

        private func isCaretOnFirstLine() -> Bool {
            let ns = (text ?? "") as NSString
            let loc = min(selectedRange.location, ns.length)
            return !ns.substring(to: loc).contains("\n")
        }

        private func isCaretOnLastLine() -> Bool {
            let ns = (text ?? "") as NSString
            let loc = min(selectedRange.location, ns.length)
            return !ns.substring(from: loc).contains("\n")
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CodexGrowingTextView
        weak var textView: ComposerUITextView?
        var focusSync = CodexComposerFocusSynchronizer()
        var isUpdatingUIView = false
        var lastSyncedText = ""
        var lastSyncedPlaceholder = ""
        var lastSyncedIsEditable = true
        var lastReportedCaret = -1
        var lastMeasuredWidth: CGFloat = 0

        init(_ parent: CodexGrowingTextView) {
            self.parent = parent
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            notifyUIKitFocusChange(to: true)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            notifyUIKitFocusChange(to: false)
        }

        private func notifyUIKitFocusChange(to focused: Bool) {
            guard focusSync.handleUIKitFocusChange(
                to: focused,
                currentBindingValue: parent.isFocused
            ) else { return }

            let commit: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                guard self.focusSync.pendingUIKitFocus == focused else { return }
                self.parent.isFocused = focused
                let bindingAcceptedWrite = (self.parent.isFocused == focused)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let action = self.focusSync.settlePendingUIKitFocus(
                        expectedPending: focused,
                        currentBindingValue: self.parent.isFocused,
                        bindingAcceptedWrite: bindingAcceptedWrite,
                        isFirstResponder: self.textView?.isFirstResponder == true
                    )
                    self.applyFocusAction(action)
                }
            }

            if isUpdatingUIView {
                DispatchQueue.main.async(execute: commit)
            } else {
                commit()
            }
        }

        func applyFocusAction(_ action: CodexComposerFocusSynchronizer.Action) {
            guard let tv = textView else { return }
            switch action {
            case .none:
                return
            case .becomeFirstResponder:
                DispatchQueue.main.async { [weak self, weak tv] in
                    guard let self, let tv else { return }
                    guard self.parent.isFocused else { return }
                    if !tv.isFirstResponder {
                        let became = tv.becomeFirstResponder()
                        if !became {
                            self.focusSync.handleBecomeFirstResponderFailed()
                            if self.parent.isFocused {
                                self.parent.isFocused = false
                            }
                        }
                    }
                }
            case .resignFirstResponder:
                DispatchQueue.main.async { [weak self, weak tv] in
                    guard let self, let tv else { return }
                    guard !self.parent.isFocused else { return }
                    if tv.isFirstResponder {
                        tv.resignFirstResponder()
                    }
                }
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            let updated = textView.text ?? ""
            lastSyncedText = updated
            if parent.text != updated {
                parent.text = updated
            }
            if let tv = textView as? ComposerUITextView {
                let hide = !updated.isEmpty
                if tv.placeholderLabel.isHidden != hide {
                    tv.placeholderLabel.isHidden = hide
                }
            }
            let caret = textView.selectedRange.location
            lastReportedCaret = caret
            if parent.caretUTF16 != caret {
                parent.caretUTF16 = caret
            }
            // Fast path: short single-line input already at minHeight skips full
            // TextKit `sizeThatFits` measurement on every keystroke.
            if updated.utf8.count < 28,
               !updated.contains("\n"),
               !textView.isScrollEnabled,
               abs(parent.measuredHeight - CodexGrowingTextView.minHeight) < 0.5,
               textView.bounds.width > 120 {
                return
            }
            recalculateHeight()
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            let caret = textView.selectedRange.location
            guard caret != lastReportedCaret else { return }
            lastReportedCaret = caret
            if parent.caretUTF16 != caret {
                DispatchQueue.main.async {
                    self.parent.caretUTF16 = caret
                }
            }
        }

        func recalculateHeight() {
            guard let tv = textView else { return }
            let fallbackWidth = (tv.window?.windowScene?.screen.bounds.width ?? 390) - 64
            let targetWidth = max(tv.bounds.width > 1 ? tv.bounds.width : fallbackWidth, 120)
            lastMeasuredWidth = targetWidth
            let fitting = tv.sizeThatFits(CGSize(width: targetWidth, height: .greatestFiniteMagnitude))
            let clamped = min(max(ceil(fitting.height), CodexGrowingTextView.minHeight), CodexGrowingTextView.maxHeight)
            let shouldScroll = fitting.height > CodexGrowingTextView.maxHeight + 1
            if tv.isScrollEnabled != shouldScroll {
                tv.isScrollEnabled = shouldScroll
            }
            if abs(parent.measuredHeight - clamped) > 0.5 {
                DispatchQueue.main.async {
                    self.parent.measuredHeight = clamped
                }
            }
        }
    }
}

// MARK: - Camera Capture Sheet

struct CodexCameraImagePicker: UIViewControllerRepresentable {
    let onImageCaptured: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let parent: CodexCameraImagePicker
        init(_ parent: CodexCameraImagePicker) { self.parent = parent }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = info[.originalImage] as? UIImage {
                parent.onImageCaptured(image)
            }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}

// MARK: - Searchable Live Model Picker Sheet (with Custom Model Input)

struct LiveModelPickerSheet: View {
    let models: [RemoteAgentCatalogModel]
    let currentModelID: String?
    var effortOptions: [CodexMobileEffortOption] = []
    var currentEffort: CodexMobileEffortOption? = nil
    var usesDirectEffortCommand: Bool = false
    var onSelectEffort: ((CodexMobileEffortOption) -> Void)? = nil
    let onSelect: (String, String, CodexMobileEffortOption?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var customModel = ""
    @State private var selectedEffort: CodexMobileEffortOption?

    init(
        models: [RemoteAgentCatalogModel],
        currentModelID: String?,
        effortOptions: [CodexMobileEffortOption] = [],
        currentEffort: CodexMobileEffortOption? = nil,
        usesDirectEffortCommand: Bool = false,
        onSelectEffort: ((CodexMobileEffortOption) -> Void)? = nil,
        onSelect: @escaping (String, String, CodexMobileEffortOption?) -> Void
    ) {
        self.models = models
        self.currentModelID = currentModelID
        self.effortOptions = effortOptions
        self.currentEffort = currentEffort
        self.usesDirectEffortCommand = usesDirectEffortCommand
        self.onSelectEffort = onSelectEffort
        self.onSelect = onSelect
        _selectedEffort = State(initialValue: currentEffort)
    }

    private var selectableModels: [RemoteAgentCatalogModel] {
        models.filter { !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private var filtered: [RemoteAgentCatalogModel] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return selectableModels }
        return selectableModels.filter {
            $0.display_name.lowercased().contains(q) || $0.id.lowercased().contains(q)
        }
    }

    private var canApplyEffortImmediately: Bool {
        guard onSelectEffort != nil else { return false }
        if usesDirectEffortCommand { return true }
        return currentModelID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    var body: some View {
        NavigationStack {
            List {
                if !effortOptions.isEmpty {
                    Section(
                        header: Text("Thinking Depth"),
                        footer: !canApplyEffortImmediately
                            ? Text("Select a model below to apply the chosen thinking depth.")
                            : nil
                    ) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(effortOptions) { option in
                                    let isSelected = selectedEffort == option
                                    Button {
                                        selectedEffort = option
                                        if canApplyEffortImmediately {
                                            onSelectEffort?(option)
                                        }
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: "bolt.fill")
                                                .font(.system(size: 10, weight: .semibold))
                                            Text(option.localizedTitle)
                                                .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                                        }
                                        .foregroundStyle(isSelected ? .white : Theme.textPrimary)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(
                                            isSelected ? Theme.accent : Theme.surfaceRaised,
                                            in: Capsule()
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section(header: Text("Custom Model")) {
                    HStack(spacing: 8) {
                        TextField(String(localized: "Model ID (e.g. gpt-5.4, sonnet)"), text: $customModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(size: 14, design: .monospaced))
                        Button(String(localized: "Switch")) {
                            let trimmed = customModel.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            let combinedEffort = usesDirectEffortCommand ? nil : selectedEffort
                            onSelect(trimmed, trimmed, combinedEffort)
                        }
                        .disabled(customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                if !filtered.isEmpty {
                    Section(header: Text("Available Models")) {
                        ForEach(filtered) { model in
                            let isCurrent = currentModelID?.caseInsensitiveCompare(model.id) == .orderedSame
                            Button {
                                let combinedEffort = usesDirectEffortCommand ? nil : selectedEffort
                                onSelect(model.id, model.display_name, combinedEffort)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(model.display_name)
                                            .font(.system(size: 15, weight: isCurrent ? .semibold : .regular))
                                            .foregroundStyle(Theme.textPrimary)
                                        if model.id != model.display_name {
                                            Text(model.id)
                                                .font(.system(size: 12, design: .monospaced))
                                                .foregroundStyle(Theme.textSecondary)
                                        }
                                    }
                                    Spacer()
                                    if isCurrent {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Theme.accent)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: Text("Search models…"))
            .navigationTitle(Text("Model & Thinking Depth"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
        }
    }
}
